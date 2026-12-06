//! Conversion du framebuffer en pixels RGBA pour la texture SDL. En mode
//! Game Boy, chaque teinte u2 prend sa couleur dans la palette choisie ;
//! en mode Game Boy Color, chaque couleur RGB555 passe en 8 bits par
//! composante, adoucie ou non par la correction des couleurs. Sans
//! dépendance à SDL : testé par `zig build test`.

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

/// Une couleur de la GBC en RGBA.
///
/// Sans correction : la conversion exacte de `gb.ppm.rgb888`, des
/// couleurs vives comme celles de cgb-acid2.
///
/// Avec correction : l'écran de la GBC, sans rétroéclairage, mélange un
/// peu les composantes et ne monte pas jusqu'au blanc pur. Les jeux ont
/// été dessinés pour cet écran : affichés tels quels sur un écran de PC,
/// ils paraissent trop saturés. Chaque composante de sortie est une
/// moyenne pondérée des trois composantes d'entrée (sur 32 parts), plafonnée
/// à 240. C'est la formule de byuu (higan, bsnes), reprise par de nombreux
/// émulateurs.
pub fn colorRgba(color: gb.ppu.Rgb555, correct: bool) Rgba {
    if (!correct) {
        const c = gb.ppm.rgb888(color);
        return .{ c[0], c[1], c[2], 0xFF };
    }
    const r: u32 = color & 0x1F;
    const g: u32 = color >> 5 & 0x1F;
    const b: u32 = color >> 10 & 0x1F;
    return .{ mixed(r * 26 + g * 4 + b * 2), mixed(g * 24 + b * 8), mixed(r * 6 + g * 4 + b * 22), 0xFF };
}

/// Une somme pondérée (poids totaux 32, composantes de 0 à 31) ramenée
/// sur 8 bits : 960 = 30 × 32 donne 240, le plus clair que l'on garde.
fn mixed(sum: u32) u8 {
    return @intCast(@min(sum, 960) >> 2);
}

pub fn toRgbaColor(framebuffer: *const gb.ppm.ColorFramebuffer, correct: bool, pixels: *Pixels) void {
    for (framebuffer, pixels) |row, *out_row| {
        for (row, out_row) |color, *out| out.* = colorRgba(color, correct);
    }
}

test "colorRgba : sans correction, la conversion de cgb-acid2" {
    try std.testing.expectEqual(Rgba{ 0xFF, 0xFF, 0xFF, 0xFF }, colorRgba(0x7FFF, false));
    try std.testing.expectEqual(Rgba{ 0xFF, 0, 0, 0xFF }, colorRgba(0x001F, false));
    try std.testing.expectEqual(Rgba{ 0x84, 0, 0x08, 0xFF }, colorRgba(16 | 1 << 10, false));
}

test "colorRgba : avec correction, couleurs adoucies et blanc à 240" {
    try std.testing.expectEqual(Rgba{ 0, 0, 0, 0xFF }, colorRgba(0, true));
    try std.testing.expectEqual(Rgba{ 240, 240, 240, 0xFF }, colorRgba(0x7FFF, true));
    // Rouge pur : 31 × 26 / 4 = 201, et un peu de bleu (31 × 6 / 4 = 46).
    try std.testing.expectEqual(Rgba{ 201, 0, 46, 0xFF }, colorRgba(0x001F, true));
    // Vert pur : un peu de rouge et de bleu (31 × 4 / 4 = 31).
    try std.testing.expectEqual(Rgba{ 31, 186, 31, 0xFF }, colorRgba(0x03E0, true));
}

test "toRgbaColor : un pixel RGBA par couleur, à sa place" {
    var fb: gb.ppm.ColorFramebuffer = @splat(@splat(0x7FFF));
    fb[height - 1][width - 1] = 0x001F;
    var pixels: Pixels = undefined;
    toRgbaColor(&fb, false, &pixels);
    try std.testing.expectEqual(Rgba{ 0xFF, 0xFF, 0xFF, 0xFF }, pixels[0][0]);
    try std.testing.expectEqual(Rgba{ 0xFF, 0, 0, 0xFF }, pixels[height - 1][width - 1]);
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
