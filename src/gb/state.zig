//! Sauvegardes d'état (save states) : encodage binaire de l'état de la
//! machine, champ par champ.
//!
//! Chaque composant a une paire `serialize` / `deserialize` qui s'appuie
//! sur `write` et `read` ci-dessous. Ces deux fonctions parcourent un
//! type à la compilation (`@typeInfo`) et écrivent ses champs dans
//! l'ordre de déclaration :
//!   - entier : little-endian, sur le nombre d'octets entier suivant
//!     (u3 → 1 octet, u11 → 2 octets, usize → toujours 8 octets) ;
//!   - bool : 1 octet (0 ou 1) ;
//!   - f32 : ses 32 bits ;
//!   - enum : sa valeur entière ;
//!   - packed struct : son entier de support ;
//!   - tableau : ses éléments à la suite ;
//!   - struct : ses champs à la suite, sauf ceux de `skip`.
//! Un pointeur ou une slice (la ROM...) ne veut rien dire dans un fichier :
//! le compilateur refuse de les écrire, il faut les mettre dans `skip`.
//!
//! À la lecture, toute valeur impossible (bool à 2, entier trop grand
//! pour son type, enum inconnue) donne `error.InvalidState`.
//!
//! Le format change dès qu'on ajoute, retire ou réordonne un champ
//! sauvegardé : il faut alors augmenter `version`.

const std = @import("std");
const Writer = std.Io.Writer;
const Reader = std.Io.Reader;

/// Les 4 premiers octets d'un fichier d'état.
pub const magic = "ZGBS";
/// Version du format, à augmenter à chaque changement de l'état sauvegardé.
pub const version: u16 = 6;

pub const ReadError = Reader.Error || error{InvalidState};

/// Le type entier, aligné sur l'octet, qui représente `T` dans le fichier.
fn Stored(comptime T: type) type {
    if (T == usize) return u64; // même fichier en 32 et 64 bits
    const info = @typeInfo(T).int;
    return @Int(info.signedness, (info.bits + 7) / 8 * 8);
}

/// Écrit `*ptr` (voir le format en tête de fichier).
pub fn write(w: *Writer, ptr: anytype) Writer.Error!void {
    return writeFields(w, ptr, &.{});
}

/// Comme `write`, mais `skip` nomme des champs de la struct à ne pas
/// écrire. Pour une valeur qui n'est pas une struct, `skip` doit être vide.
pub fn writeFields(w: *Writer, ptr: anytype, comptime skip: []const []const u8) Writer.Error!void {
    const T = @typeInfo(@TypeOf(ptr)).pointer.child;
    switch (@typeInfo(T)) {
        .bool => try w.writeByte(@intFromBool(ptr.*)),
        .int => try w.writeInt(Stored(T), ptr.*, .little),
        .float => try w.writeInt(u32, @bitCast(@as(f32, ptr.*)), .little),
        .@"enum" => |info| try write(w, &@as(info.tag_type, @backingInt(ptr.*))),
        .array => |info| if (info.child == u8) {
            try w.writeAll(ptr);
        } else for (ptr) |*item| try write(w, item),
        .@"struct" => |info| if (info.backing_integer) |Int| {
            try write(w, &@as(Int, @bitCast(ptr.*)));
        } else inline for (info.field_names) |name| {
            if (comptime !contains(skip, name)) try write(w, &@field(ptr, name));
        },
        else => @compileError("state : type non sérialisable : " ++ @typeName(T)),
    }
    if (skip.len > 0 and @typeInfo(T) != .@"struct") @compileError("state : skip sur un type qui n'est pas une struct");
}

/// Relit dans `*ptr` ce qu'a écrit `write`.
pub fn read(r: *Reader, ptr: anytype) ReadError!void {
    return readFields(r, ptr, &.{});
}

/// Relit ce qu'a écrit `writeFields` avec le même `skip`. Les champs de
/// `skip` gardent leur valeur.
pub fn readFields(r: *Reader, ptr: anytype, comptime skip: []const []const u8) ReadError!void {
    const T = @typeInfo(@TypeOf(ptr)).pointer.child;
    switch (@typeInfo(T)) {
        .bool => ptr.* = switch (try r.takeByte()) {
            0 => false,
            1 => true,
            else => return error.InvalidState,
        },
        .int => ptr.* = std.math.cast(T, try r.takeInt(Stored(T), .little)) orelse return error.InvalidState,
        .float => ptr.* = @as(f32, @bitCast(try r.takeInt(u32, .little))),
        .@"enum" => |info| {
            var tag: info.tag_type = undefined;
            try read(r, &tag);
            ptr.* = std.enums.fromInt(T, tag) orelse return error.InvalidState;
        },
        .array => |info| if (info.child == u8) {
            try r.readSliceAll(ptr);
        } else for (ptr) |*item| try read(r, item),
        .@"struct" => |info| if (info.backing_integer) |Int| {
            var bits: Int = undefined;
            try read(r, &bits);
            ptr.* = @bitCast(bits);
        } else inline for (info.field_names) |name| {
            if (comptime !contains(skip, name)) try read(r, &@field(ptr, name));
        },
        else => @compileError("state : type non sérialisable : " ++ @typeName(T)),
    }
}

fn contains(comptime names: []const []const u8, comptime name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

// --- Tests ------------------------------------------------------------------

const testing = std.testing;

const Sample = struct {
    flag: bool = true,
    small: u3 = 5,
    wide: u11 = 0x7AB,
    signed: i32 = -12345,
    size: usize = 42,
    ratio: f32 = 0.25,
    mode: enum(u2) { a, b, c } = .c,
    bits: packed struct(u8) { lo: u4 = 0xA, hi: u4 = 0x5 } = .{},
    bytes: [3]u8 = .{ 1, 2, 3 },
    nested: [2]struct { x: u16 = 0xBEEF } = .{ .{}, .{} },
    ignored: []const u8 = "pas écrit",
};

test "write puis read : même valeur, champs ignorés intacts" {
    var buf: [128]u8 = undefined;
    var w: Writer = .fixed(&buf);
    const original: Sample = .{};
    try writeFields(&w, &original, &.{"ignored"});
    // 1 + 1 + 2 + 4 + 8 + 4 + 1 + 1 + 3 + 2 × 2 octets.
    try testing.expectEqual(@as(usize, 29), w.buffered().len);

    var copy: Sample = .{
        .flag = false,
        .small = 0,
        .wide = 0,
        .signed = 0,
        .size = 0,
        .ratio = 0,
        .mode = .a,
        .bits = .{ .lo = 0, .hi = 0 },
        .bytes = @splat(0),
        .nested = .{ .{ .x = 0 }, .{ .x = 0 } },
        .ignored = "gardé",
    };
    var r: Reader = .fixed(w.buffered());
    try readFields(&r, &copy, &.{"ignored"});
    try testing.expectEqual(original.flag, copy.flag);
    try testing.expectEqual(original.small, copy.small);
    try testing.expectEqual(original.wide, copy.wide);
    try testing.expectEqual(original.signed, copy.signed);
    try testing.expectEqual(original.size, copy.size);
    try testing.expectEqual(original.ratio, copy.ratio);
    try testing.expectEqual(original.mode, copy.mode);
    try testing.expectEqual(original.bits, copy.bits);
    try testing.expectEqualSlices(u8, &original.bytes, &copy.bytes);
    try testing.expectEqual(original.nested[1].x, copy.nested[1].x);
    try testing.expectEqualStrings("gardé", copy.ignored);
    try testing.expectEqual(@as(usize, 0), r.bufferedLen());
}

test "read : valeurs impossibles et fichier tronqué refusés" {
    var flag: bool = false;
    var r: Reader = .fixed(&.{2});
    try testing.expectError(error.InvalidState, read(&r, &flag));

    var small: u3 = 0;
    r = .fixed(&.{8});
    try testing.expectError(error.InvalidState, read(&r, &small));

    var mode: enum(u2) { a, b, c } = .a;
    r = .fixed(&.{3});
    try testing.expectError(error.InvalidState, read(&r, &mode));

    var word: u16 = 0;
    r = .fixed(&.{0x12});
    try testing.expectError(error.EndOfStream, read(&r, &word));
}
