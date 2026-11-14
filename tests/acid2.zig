//! Harnais dmg-acid2 (https://github.com/mattcurrie/dmg-acid2).
//!
//! La ROM dessine un visage qui teste le fond, la fenêtre et les sprites,
//! puis exécute `LD B,B` (opcode 0x40), le « point d'arrêt » des
//! émulateurs de debug, pour signaler qu'elle a fini. On s'arrête là (ou
//! après `max_frames`) et on compare le framebuffer, pixel par pixel, à
//! l'image de référence. En cas d'échec, l'image obtenue est écrite dans
//! acid2-actual.ppm et le nombre de pixels différents est affiché.
//!
//! Fichiers attendus dans test-roms/dmg-acid2 (ignoré par git) :
//! - dmg-acid2.gb : la ROM, depuis les releases GitHub (le dépôt ne
//!   contient que le source assembleur) ;
//! - reference-dmg.png : img/reference-dmg.png du dépôt, décodé par
//!   tests/png.zig. Ses gris sont ceux indiqués par le README
//!   ($00, $55, $AA, $FF), soit `gb.ppm.gray_levels`.
//!
//! Comme pour Blargg, le test est sauté si un fichier manque, sauf avec
//! `-Drequire-test-roms` (CI).
//!
//! Usage : zig build acid2 (ou zig build test, qui l'inclut)

const std = @import("std");
const gb = @import("gb");
const build_options = @import("build_options");
const png = @import("png.zig");

const rom_path = "test-roms/dmg-acid2/dmg-acid2.gb";
const reference_path = "test-roms/dmg-acid2/reference-dmg.png";
const actual_path = "acid2-actual.ppm";

/// La ROM finit en quelques frames ; au-delà, elle est bloquée.
const max_frames = 60;
const m_cycles_per_frame = gb.ppu.dots_per_frame / 4;

const width = gb.ppu.screen_width;
const height = gb.ppu.screen_height;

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

test "dmg-acid2 : image identique à la référence" {
    const allocator = std.testing.allocator;

    const rom = try readTestFile(rom_path, allocator);
    defer allocator.free(rom);
    const reference_png = try readTestFile(reference_path, allocator);
    defer allocator.free(reference_png);
    const reference = try png.decode(allocator, reference_png);
    defer reference.deinit(allocator);
    if (reference.width != width or reference.height != height) {
        std.debug.print("{s} : {d} × {d}, {d} × {d} attendu\n", .{ reference_path, reference.width, reference.height, width, height });
        return error.BadReference;
    }

    _ = try gb.cartridge.Header.parse(rom);
    const gameboy = try allocator.create(gb.GameBoy);
    defer allocator.destroy(gameboy);
    gameboy.* = gb.GameBoy.init(.{ .rom_only = .{ .rom = rom } });
    const cpu = &gameboy.cpu;
    const bus = &gameboy.bus;

    var cycles: u64 = 0;
    const finished = while (cycles < max_frames * m_cycles_per_frame) {
        // Le prochain `step` exécutera-t-il l'opcode en PC ? Pas s'il est
        // en HALT ou s'il prend une interruption.
        const dispatch = cpu.ime and bus.ie & bus.if_ & 0x1F != 0;
        if (!cpu.halted and !dispatch and bus.read(cpu.pc) == 0x40) break true;
        cycles += gameboy.step() catch |err| {
            std.debug.print("PC={X:0>4} opcode {X:0>2} : {s}\n", .{ cpu.pc, bus.read(cpu.pc), @errorName(err) });
            return err;
        };
    } else false;

    const framebuffer = &bus.ppu.framebuffer;
    var diff: usize = 0;
    var first: ?[2]usize = null;
    for (framebuffer, 0..) |row, y| {
        for (row, 0..) |shade, x| {
            if (gb.ppm.gray_levels[shade] != reference.gray[y * width + x]) {
                if (first == null) first = .{ x, y };
                diff += 1;
            }
        }
    }
    if (diff == 0 and finished) return;

    if (!finished) std.debug.print("\ndmg-acid2 : LD B,B jamais atteint en {d} frames\n", .{max_frames});
    const io = std.testing.io;
    const file = try std.Io.Dir.cwd().createFile(io, actual_path, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var file_writer = file.writer(io, &buf);
    try gb.writePpm(framebuffer, &file_writer.interface);
    try file_writer.interface.flush();

    std.debug.print("\ndmg-acid2 : {d} pixels sur {d} diffèrent", .{ diff, width * height });
    if (first) |p| std.debug.print(" (premier en x={d}, y={d})", .{ p[0], p[1] });
    std.debug.print(", image écrite dans {s}\n", .{actual_path});
    return error.Acid2Mismatch;
}

test {
    _ = png;
}
