//! Conversion du framebuffer (une teinte u2 par pixel) en pixels RGBA
//! pour la texture SDL. Sans dépendance à SDL : testé par `zig build test`.

const gb = @import("gb");

pub const width = gb.ppu.screen_width;
pub const height = gb.ppu.screen_height;

/// Un pixel au format SDL_PIXELFORMAT_RGBA32 : les octets R, G, B, A dans
/// cet ordre en mémoire, quel que soit le boutisme de la machine.
pub const Rgba = [4]u8;

/// Les gris de dmg-acid2 ($FF, $AA, $55, $00), opaques. Une palette
/// verte « façon DMG » se remplacera ici.
pub const colors: [4]Rgba = blk: {
    var c: [4]Rgba = undefined;
    for (&c, gb.ppm.gray_levels) |*rgba, g| rgba.* = .{ g, g, g, 0xFF };
    break :blk c;
};

/// Ligne par ligne, comme le framebuffer : `pixels[y][x]`.
pub const Pixels = [height][width]Rgba;

pub fn toRgba(framebuffer: *const gb.ppm.Framebuffer, pixels: *Pixels) void {
    for (framebuffer, pixels) |row, *out_row| {
        for (row, out_row) |shade, *out| out.* = colors[shade];
    }
}

test "toRgba : une couleur opaque par teinte" {
    const std = @import("std");
    var fb: gb.ppm.Framebuffer = @splat(@splat(0));
    fb[0][1] = 1;
    fb[0][2] = 2;
    fb[height - 1][width - 1] = 3;
    var pixels: Pixels = undefined;
    toRgba(&fb, &pixels);
    try std.testing.expectEqual(Rgba{ 0xFF, 0xFF, 0xFF, 0xFF }, pixels[0][0]);
    try std.testing.expectEqual(Rgba{ 0xAA, 0xAA, 0xAA, 0xFF }, pixels[0][1]);
    try std.testing.expectEqual(Rgba{ 0x55, 0x55, 0x55, 0xFF }, pixels[0][2]);
    try std.testing.expectEqual(Rgba{ 0x00, 0x00, 0x00, 0xFF }, pixels[height - 1][width - 1]);
    // Pas de bourrage : la texture reçoit `width * 4` octets par ligne.
    try std.testing.expectEqual(width * height * 4, @sizeOf(Pixels));
}
