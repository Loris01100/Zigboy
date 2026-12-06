//! Harnais dmg-acid2 (https://github.com/mattcurrie/dmg-acid2) et
//! cgb-acid2 (https://github.com/mattcurrie/cgb-acid2).
//!
//! Chaque ROM dessine un visage qui teste le fond, la fenêtre et les
//! sprites, puis exécute `LD B,B` (opcode 0x40), le « point d'arrêt » des
//! émulateurs de debug, pour signaler qu'elle a fini. On s'arrête là (ou
//! après `max_frames`) et on compare l'image, pixel par pixel, à la
//! référence. En cas d'échec, l'image obtenue est écrite dans un fichier
//! PPM et le nombre de pixels différents est affiché.
//!
//! Fichiers attendus (test-roms/ est ignoré par git) :
//! - test-roms/dmg-acid2/dmg-acid2.gb et test-roms/cgb-acid2/cgb-acid2.gbc :
//!   les ROMs, depuis les releases GitHub (les dépôts ne contiennent que
//!   le source assembleur) ;
//! - reference-dmg.png et reference.png : le dossier img/ de chaque dépôt,
//!   décodé par tests/png.zig. Les gris de dmg-acid2 sont
//!   `gb.ppm.gray_levels` ; les couleurs de cgb-acid2 passent de 5 à
//!   8 bits par `gb.ppm.rgb888`.
//!
//! cgb-acid2 tourne en mode GBC : son octet 0x0143 vaut 0xC0.
//!
//! Comme pour Blargg, le test est sauté si un fichier manque, sauf avec
//! `-Drequire-test-roms` (CI).
//!
//! Usage : zig build acid2 (ou zig build test, qui l'inclut)

const std = @import("std");
const gb = @import("gb");
const build_options = @import("build_options");
const png = @import("png.zig");

/// Les ROMs finissent en une dizaine de frames ; au-delà, elles sont
/// bloquées.
const max_frames = 60;
const m_cycles_per_frame = gb.ppu.dots_per_frame / 4;

const width = gb.ppu.screen_width;
const height = gb.ppu.screen_height;

const Case = struct {
    name: []const u8,
    rom_path: []const u8,
    reference_path: []const u8,
    actual_path: []const u8,
};

const dmg_acid2: Case = .{
    .name = "dmg-acid2",
    .rom_path = "test-roms/dmg-acid2/dmg-acid2.gb",
    .reference_path = "test-roms/dmg-acid2/reference-dmg.png",
    .actual_path = "acid2-actual.ppm",
};

const cgb_acid2: Case = .{
    .name = "cgb-acid2",
    .rom_path = "test-roms/cgb-acid2/cgb-acid2.gbc",
    .reference_path = "test-roms/cgb-acid2/reference.png",
    .actual_path = "cgb-acid2-actual.ppm",
};

/// Lit un fichier de test, ou saute le test s'il manque (hors CI).
fn readTestFile(path: []const u8, allocator: std.mem.Allocator) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => {
            if (build_options.require_test_roms) {
                std.debug.print("fichier introuvable : {s}\n", .{path});
                return err;
            }
            return error.SkipZigTest;
        },
        else => return err,
    };
}

/// Lance la ROM de `case` dans le modèle choisi par son en-tête, puis
/// compare l'image à la référence.
fn run(case: Case) !void {
    const allocator = std.testing.allocator;

    const rom = try readTestFile(case.rom_path, allocator);
    defer allocator.free(rom);
    const reference_png = try readTestFile(case.reference_path, allocator);
    defer allocator.free(reference_png);
    const reference = try png.decode(allocator, reference_png);
    defer reference.deinit(allocator);
    if (reference.width != width or reference.height != height) {
        std.debug.print("{s} : {d} × {d}, {d} × {d} attendu\n", .{ case.reference_path, reference.width, reference.height, width, height });
        return error.BadReference;
    }

    const model = gb.Model.detect((try gb.cartridge.Header.parse(rom)).cgb_flag);
    const gameboy = try allocator.create(gb.GameBoy);
    defer allocator.destroy(gameboy);
    gameboy.* = gb.GameBoy.initModel(try gb.Cartridge.init(rom), model);
    const cpu = &gameboy.cpu;
    const bus = &gameboy.bus;

    var cycles: u64 = 0;
    const finished = while (cycles < max_frames * m_cycles_per_frame) {
        // Le prochain `step` exécutera-t-il l'opcode en PC ? Pas s'il est
        // en HALT ou s'il prend une interruption.
        const dispatch = cpu.ime and bus.ie & bus.if_ & 0x1F != 0;
        if (!cpu.halted and !dispatch and bus.read(cpu.pc) == 0x40) break true;
        cycles += gameboy.step();
        if (cpu.locked) {
            std.debug.print("PC={X:0>4} : CPU bloqué par un opcode illégal\n", .{cpu.pc});
            return error.CpuLocked;
        }
    } else false;

    var diff: usize = 0;
    var first: ?[2]usize = null;
    for (0..height) |y| {
        for (0..width) |x| {
            const actual = switch (model) {
                .dmg => @as([3]u8, @splat(gb.ppm.gray_levels[bus.ppu.framebuffer[y][x]])),
                .cgb => gb.ppm.rgb888(bus.ppu.color_framebuffer[y][x]),
            };
            if (!std.mem.eql(u8, &actual, &reference.rgb[y * width + x])) {
                if (first == null) first = .{ x, y };
                diff += 1;
            }
        }
    }
    if (diff == 0 and finished) return;

    if (!finished) std.debug.print("\n{s} : LD B,B jamais atteint en {d} frames\n", .{ case.name, max_frames });
    const io = std.testing.io;
    const file = try std.Io.Dir.cwd().createFile(io, case.actual_path, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var file_writer = file.writer(io, &buf);
    switch (model) {
        .dmg => try gb.writePpm(&bus.ppu.framebuffer, &file_writer.interface),
        .cgb => try gb.ppm.writePpmColor(&bus.ppu.color_framebuffer, &file_writer.interface),
    }
    try file_writer.interface.flush();

    std.debug.print("\n{s} : {d} pixels sur {d} diffèrent", .{ case.name, diff, width * height });
    if (first) |p| std.debug.print(" (premier en x={d}, y={d})", .{ p[0], p[1] });
    std.debug.print(", image écrite dans {s}\n", .{case.actual_path});
    return error.Acid2Mismatch;
}

test "dmg-acid2 : image identique à la référence" {
    try run(dmg_acid2);
}

test "cgb-acid2 : image identique à la référence" {
    try run(cgb_acid2);
}

test {
    _ = png;
}
