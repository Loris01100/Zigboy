//! Conversion du framebuffer (une teinte u2 par pixel) en pixels RGBA
//! pour la texture SDL, avec la palette choisie. Sans dépendance à SDL :
//! testé par `zig build test`.

const std = @import("std");
const gb = @import("gb");

pub const width = gb.ppu.screen_width;
pub const height = gb.ppu.screen_height;

/// Un pixel au format SDL_PIXELFORMAT_RGBA32 : les octets R, G, B, A dans
/// cet ordre en mémoire, quel que soit le boutisme de la machine.
pub const Rgba = [4]u8;

/// Les quatre couleurs d'une palette, de la teinte 0 (la plus claire) à
/// la teinte 3 (la plus foncée).
pub const Colors = [4]Rgba;

/// Les palettes proposées (option `palette.nom`, F1 en jeu). `perso`
/// prend ses couleurs dans zigboy.ini.
pub const Palette = enum {
    /// Les gris de dmg-acid2 ($FF, $AA, $55, $00).
    gris,
    /// Le vert olive de l'écran du premier Game Boy.
    dmg,
    /// Les gris verdâtres de l'écran du Game Boy Pocket.
    pocket,
    perso,

    /// La palette suivante, en revenant à la première après la dernière.
    pub fn next(self: Palette) Palette {
        const n = std.enums.values(Palette).len;
        return @fromBackingInt(@intCast((@as(usize, @backingInt(self)) + 1) % n));
    }

    /// Les couleurs de la palette ; `custom` sert pour `perso`.
    pub fn colors(self: Palette, custom: Colors) Colors {
        return switch (self) {
            .gris => gray,
            .dmg => .{ rgb(0x9BBC0F), rgb(0x8BAC0F), rgb(0x306230), rgb(0x0F380F) },
            .pocket => .{ rgb(0xC4CFA1), rgb(0x8B956D), rgb(0x4D533C), rgb(0x1F1F1F) },
            .perso => custom,
        };
    }
};

const gray: Colors = blk: {
    var c: Colors = undefined;
    for (&c, gb.ppm.gray_levels) |*rgba, g| rgba.* = .{ g, g, g, 0xFF };
    break :blk c;
};

/// Une couleur opaque à partir de sa valeur 0xRRGGBB.
pub fn rgb(value: u24) Rgba {
    return .{ @truncate(value >> 16), @truncate(value >> 8), @truncate(value), 0xFF };
}

/// Lit une couleur écrite `RRGGBB` ou `#RRGGBB` (hexadécimal).
pub fn parseRgb(text: []const u8) !Rgba {
    const digits = if (std.mem.startsWith(u8, text, "#")) text[1..] else text;
    if (digits.len != 6) return error.InvalidColor;
    // parseInt accepterait aussi un signe ou des « _ ».
    for (digits) |ch| if (!std.ascii.isHex(ch)) return error.InvalidColor;
    return rgb(std.fmt.parseInt(u24, digits, 16) catch unreachable);
}

/// Ligne par ligne, comme le framebuffer : `pixels[y][x]`.
pub const Pixels = [height][width]Rgba;

pub fn toRgba(framebuffer: *const gb.ppm.Framebuffer, colors: *const Colors, pixels: *Pixels) void {
    for (framebuffer, pixels) |row, *out_row| {
        for (row, out_row) |shade, *out| out.* = colors[shade];
    }
}

test "toRgba : une couleur opaque par teinte" {
    var fb: gb.ppm.Framebuffer = @splat(@splat(0));
    fb[0][1] = 1;
    fb[0][2] = 2;
    fb[height - 1][width - 1] = 3;
    var pixels: Pixels = undefined;
    toRgba(&fb, &gray, &pixels);
    try std.testing.expectEqual(Rgba{ 0xFF, 0xFF, 0xFF, 0xFF }, pixels[0][0]);
    try std.testing.expectEqual(Rgba{ 0xAA, 0xAA, 0xAA, 0xFF }, pixels[0][1]);
    try std.testing.expectEqual(Rgba{ 0x55, 0x55, 0x55, 0xFF }, pixels[0][2]);
    try std.testing.expectEqual(Rgba{ 0x00, 0x00, 0x00, 0xFF }, pixels[height - 1][width - 1]);
    // Pas de bourrage : la texture reçoit `width * 4` octets par ligne.
    try std.testing.expectEqual(width * height * 4, @sizeOf(Pixels));
}

test "Palette : next fait le tour, perso prend les couleurs données" {
    try std.testing.expectEqual(Palette.dmg, Palette.gris.next());
    try std.testing.expectEqual(Palette.gris, Palette.perso.next());
    const custom: Colors = .{ rgb(1), rgb(2), rgb(3), rgb(4) };
    try std.testing.expectEqual(custom, Palette.perso.colors(custom));
    try std.testing.expectEqual(gray, Palette.gris.colors(custom));
}

test "parseRgb : avec ou sans #, six chiffres hexadécimaux" {
    try std.testing.expectEqual(Rgba{ 0x9B, 0xBC, 0x0F, 0xFF }, try parseRgb("9BBC0F"));
    try std.testing.expectEqual(Rgba{ 0x9B, 0xBC, 0x0F, 0xFF }, try parseRgb("#9bbc0f"));
    try std.testing.expectError(error.InvalidColor, parseRgb("9BBC0"));
    try std.testing.expectError(error.InvalidColor, parseRgb("GGGGGG"));
    try std.testing.expectError(error.InvalidColor, parseRgb("+9BBC0"));
}
