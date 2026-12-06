//! Harnais pour les ROMs de test de Blargg (cpu_instrs, instr_timing,
//! dmg_sound).
//!
//! Chaque ROM écrit son résultat en texte sur le port série. `runBlargg`
//! exécute la ROM jusqu'à lire `Passed` ou `Failed` dans ce texte, ou
//! jusqu'à `max_cycles`. En cas d'échec, le test affiche toute la sortie
//! série. Un bloc `test` par ROM : on voit tout de suite laquelle casse.
//!
//! Les ROMs vivent dans test-roms/gb-test-roms (ignoré par git, cloner
//! https://github.com/retrio/gb-test-roms). Si une ROM manque, son test
//! est sauté plutôt que de faire échouer `zig build test`, sauf avec
//! `-Drequire-test-roms` (CI) : là, une ROM manquante est une erreur.

const std = @import("std");
const gb = @import("gb");
const build_options = @import("build_options");

const rom_dir = "test-roms/gb-test-roms/";

/// Délai maximal en M-cycles (~1,05 million par seconde émulée).
/// Les ROMs les plus longues de cpu_instrs finissent bien avant.
const max_cycles: u64 = 200_000_000;

const Outcome = enum { passed, failed, timeout, cpu_error };

fn runBlargg(path: []const u8) !void {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const rom = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => {
            if (build_options.require_test_roms) {
                std.debug.print("ROM introuvable : {s}\n", .{path});
                return err;
            }
            return error.SkipZigTest;
        },
        else => return err,
    };
    defer allocator.free(rom);

    const gameboy = try allocator.create(gb.GameBoy);
    defer allocator.destroy(gameboy);
    gameboy.* = gb.GameBoy.init(try gb.Cartridge.init(rom));
    const bus = &gameboy.bus;

    var cycles: u64 = 0;
    // Longueur du tampon série au dernier examen : on ne cherche
    // Passed/Failed que lorsqu'un octet est arrivé.
    var seen_len: usize = 0;
    const outcome: Outcome = while (cycles < max_cycles) {
        // Une instruction, puis le timer avance d'autant qu'elle a duré.
        cycles += gameboy.step();
        if (gameboy.cpu.locked) {
            std.debug.print("PC={X:0>4} : CPU bloqué par un opcode illégal\n", .{gameboy.cpu.pc});
            break .cpu_error;
        }
        const len = bus.serial.len;
        if (len != seen_len) {
            seen_len = len;
            const out = bus.serial.slice();
            if (std.mem.indexOf(u8, out, "Passed") != null) break .passed;
            if (std.mem.indexOf(u8, out, "Failed") != null) break .failed;
        }
    } else .timeout;

    if (outcome == .passed) return;
    std.debug.print(
        "\n{s} : {s} après {d} M-cycles, sortie série :\n{s}\n",
        .{ path, @tagName(outcome), cycles, bus.serial.slice() },
    );
    return error.BlarggFailed;
}

test "cpu_instrs 01-special" {
    try runBlargg(rom_dir ++ "cpu_instrs/individual/01-special.gb");
}
test "cpu_instrs 02-interrupts" {
    try runBlargg(rom_dir ++ "cpu_instrs/individual/02-interrupts.gb");
}
test "cpu_instrs 03-op sp,hl" {
    try runBlargg(rom_dir ++ "cpu_instrs/individual/03-op sp,hl.gb");
}
test "cpu_instrs 04-op r,imm" {
    try runBlargg(rom_dir ++ "cpu_instrs/individual/04-op r,imm.gb");
}
test "cpu_instrs 05-op rp" {
    try runBlargg(rom_dir ++ "cpu_instrs/individual/05-op rp.gb");
}
test "cpu_instrs 06-ld r,r" {
    try runBlargg(rom_dir ++ "cpu_instrs/individual/06-ld r,r.gb");
}
test "cpu_instrs 07-jr,jp,call,ret,rst" {
    try runBlargg(rom_dir ++ "cpu_instrs/individual/07-jr,jp,call,ret,rst.gb");
}
test "cpu_instrs 08-misc instrs" {
    try runBlargg(rom_dir ++ "cpu_instrs/individual/08-misc instrs.gb");
}
test "cpu_instrs 09-op r,r" {
    try runBlargg(rom_dir ++ "cpu_instrs/individual/09-op r,r.gb");
}
test "cpu_instrs 10-bit ops" {
    try runBlargg(rom_dir ++ "cpu_instrs/individual/10-bit ops.gb");
}
test "cpu_instrs 11-op a,(hl)" {
    try runBlargg(rom_dir ++ "cpu_instrs/individual/11-op a,(hl).gb");
}
// Les onze tests à la suite, sur une ROM MBC1 de 64 Kio : n'écrit
// « Passed » qu'à la toute fin, si tous ont réussi.
test "cpu_instrs (ROM complète)" {
    try runBlargg(rom_dir ++ "cpu_instrs/cpu_instrs.gb");
}
test "instr_timing" {
    try runBlargg(rom_dir ++ "instr_timing/instr_timing.gb");
}

// --- dmg_sound -------------------------------------------------------------
//
// Ces ROMs n'écrivent rien sur le port série : leur résultat est dans la
// RAM de la cartouche. $A001..$A003 valent DE B0 61 (signature) une fois
// le test lancé ; $A000 vaut 0x80 tant qu'il tourne, puis son code de
// sortie (0 = réussi). Le texte affiché suit en $A004, terminé par 0.

fn runBlarggMemory(path: []const u8) !void {
    return runBlarggMemoryModel(path, null);
}

/// Comme `runBlarggMemory`, sur le modèle `forced` s'il est donné plutôt
/// que celui qu'annonce l'en-tête.
fn runBlarggMemoryModel(path: []const u8, forced: ?gb.Model) !void {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const rom = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => {
            if (build_options.require_test_roms) {
                std.debug.print("ROM introuvable : {s}\n", .{path});
                return err;
            }
            return error.SkipZigTest;
        },
        else => return err,
    };
    defer allocator.free(rom);

    const gameboy = try allocator.create(gb.GameBoy);
    defer allocator.destroy(gameboy);
    // Les ROMs cgb_sound se déclarent GBC (0x0143) : le modèle suit l'en-tête.
    const model = forced orelse gb.Model.detect((try gb.cartridge.Header.parse(rom)).cgb_flag);
    gameboy.* = gb.GameBoy.initModel(try gb.Cartridge.init(rom), model);
    const ram = gameboy.bus.cart.ram();

    var cycles: u64 = 0;
    var next_check: u64 = 0;
    const outcome: Outcome = while (cycles < max_cycles) {
        cycles += gameboy.step();
        if (gameboy.cpu.locked) {
            std.debug.print("PC={X:0>4} : CPU bloqué par un opcode illégal\n", .{gameboy.cpu.pc});
            break .cpu_error;
        }
        // Lire la RAM à chaque instruction coûterait cher : toutes les
        // ~10 ms émulées suffisent.
        if (cycles < next_check) continue;
        next_check = cycles + 10_000;
        if (!std.mem.eql(u8, ram[1..4], &.{ 0xDE, 0xB0, 0x61 }) or ram[0] == 0x80) continue;
        break if (ram[0] == 0) .passed else .failed;
    } else .timeout;

    if (outcome == .passed) return;
    const text = std.mem.sliceTo(ram[4..], 0);
    std.debug.print(
        "\n{s} : {s} après {d} M-cycles, code {d}, texte :\n{s}\n",
        .{ path, @tagName(outcome), cycles, ram[0], text },
    );
    return error.BlarggFailed;
}

// Sur DMG, 09, 10 et 12 sont laissées de côté : elles lisent, écrivent ou
// re-déclenchent la RAM d'onde pendant que le canal 3 joue, et le résultat
// dépend du cycle d'horloge exact de l'accès dans l'instruction. Notre CPU
// exécute une instruction d'un bloc, puis fait avancer l'APU.

test "dmg_sound 01-registers" {
    try runBlarggMemory(rom_dir ++ "dmg_sound/rom_singles/01-registers.gb");
}
test "dmg_sound 02-len ctr" {
    try runBlarggMemory(rom_dir ++ "dmg_sound/rom_singles/02-len ctr.gb");
}
test "dmg_sound 03-trigger" {
    try runBlarggMemory(rom_dir ++ "dmg_sound/rom_singles/03-trigger.gb");
}
test "dmg_sound 04-sweep" {
    try runBlarggMemory(rom_dir ++ "dmg_sound/rom_singles/04-sweep.gb");
}
test "dmg_sound 05-sweep details" {
    try runBlarggMemory(rom_dir ++ "dmg_sound/rom_singles/05-sweep details.gb");
}
test "dmg_sound 06-overflow on trigger" {
    try runBlarggMemory(rom_dir ++ "dmg_sound/rom_singles/06-overflow on trigger.gb");
}
test "dmg_sound 07-len sweep period sync" {
    try runBlarggMemory(rom_dir ++ "dmg_sound/rom_singles/07-len sweep period sync.gb");
}
test "dmg_sound 08-len ctr during power" {
    try runBlarggMemory(rom_dir ++ "dmg_sound/rom_singles/08-len ctr during power.gb");
}
test "dmg_sound 11-regs after power" {
    try runBlarggMemory(rom_dir ++ "dmg_sound/rom_singles/11-regs after power.gb");
}

// --- cgb_sound -------------------------------------------------------------
//
// Les mêmes tests en mode GBC. 08 et 11 diffèrent de la DMG : l'extinction
// y efface les compteurs de longueur. 09, 10 et 12 passent ici : sur GBC,
// la RAM d'onde reste accessible pendant que le canal 3 joue, le résultat
// ne dépend donc plus du M-cycle exact de l'accès.

test "cgb_sound 01-registers" {
    try runBlarggMemory(rom_dir ++ "cgb_sound/rom_singles/01-registers.gb");
}
test "cgb_sound 02-len ctr" {
    try runBlarggMemory(rom_dir ++ "cgb_sound/rom_singles/02-len ctr.gb");
}
test "cgb_sound 03-trigger" {
    try runBlarggMemory(rom_dir ++ "cgb_sound/rom_singles/03-trigger.gb");
}
test "cgb_sound 04-sweep" {
    try runBlarggMemory(rom_dir ++ "cgb_sound/rom_singles/04-sweep.gb");
}
test "cgb_sound 05-sweep details" {
    try runBlarggMemory(rom_dir ++ "cgb_sound/rom_singles/05-sweep details.gb");
}
test "cgb_sound 06-overflow on trigger" {
    try runBlarggMemory(rom_dir ++ "cgb_sound/rom_singles/06-overflow on trigger.gb");
}
test "cgb_sound 07-len sweep period sync" {
    try runBlarggMemory(rom_dir ++ "cgb_sound/rom_singles/07-len sweep period sync.gb");
}
test "cgb_sound 08-len ctr during power" {
    try runBlarggMemory(rom_dir ++ "cgb_sound/rom_singles/08-len ctr during power.gb");
}
test "cgb_sound 09-wave read while on" {
    try runBlarggMemory(rom_dir ++ "cgb_sound/rom_singles/09-wave read while on.gb");
}
test "cgb_sound 10-wave trigger while on" {
    try runBlarggMemory(rom_dir ++ "cgb_sound/rom_singles/10-wave trigger while on.gb");
}
test "cgb_sound 11-regs after power" {
    try runBlarggMemory(rom_dir ++ "cgb_sound/rom_singles/11-regs after power.gb");
}
test "cgb_sound 12-wave" {
    try runBlarggMemory(rom_dir ++ "cgb_sound/rom_singles/12-wave.gb");
}

// --- oam_bug ---------------------------------------------------------------
//
// Bug de corruption de l'OAM de la DMG : un accès (ou un incrément 16 bits)
// dans 0xFE00..0xFEFF pendant le mode 2 abîme la rangée que lit le PPU.
// Le résultat dépend du M-cycle exact de l'accès dans la ligne. Comme
// dmg_sound, ces ROMs écrivent leur résultat en RAM de cartouche. Leur
// en-tête les dit compatibles GBC (0x80), mais la GBC n'a pas ce bug :
// elles tournent en DMG.

fn runBlarggMemoryDmg(path: []const u8) !void {
    return runBlarggMemoryModel(path, .dmg);
}

test "oam_bug 1-lcd_sync" {
    try runBlarggMemoryDmg(rom_dir ++ "oam_bug/rom_singles/1-lcd_sync.gb");
}
test "oam_bug 2-causes" {
    try runBlarggMemoryDmg(rom_dir ++ "oam_bug/rom_singles/2-causes.gb");
}
test "oam_bug 3-non_causes" {
    try runBlarggMemoryDmg(rom_dir ++ "oam_bug/rom_singles/3-non_causes.gb");
}
test "oam_bug 4-scanline_timing" {
    try runBlarggMemoryDmg(rom_dir ++ "oam_bug/rom_singles/4-scanline_timing.gb");
}
test "oam_bug 5-timing_bug" {
    try runBlarggMemoryDmg(rom_dir ++ "oam_bug/rom_singles/5-timing_bug.gb");
}
test "oam_bug 6-timing_no_bug" {
    try runBlarggMemoryDmg(rom_dir ++ "oam_bug/rom_singles/6-timing_no_bug.gb");
}
test "oam_bug 8-instr_effect" {
    try runBlarggMemoryDmg(rom_dir ++ "oam_bug/rom_singles/8-instr_effect.gb");
}
// 7-timing_effect n'est lancée que dans la ROM complète : seule, elle
// affiche l'OAM après chacune des ~19 corruptions, et ce texte, écrit
// sans limite à partir de $A004, dépasse $BFFF et écrase son propre code
// en $C000. La ROM complète n'affiche que « 07:ok » et vérifie le même CRC.
test "oam_bug (ROM complète)" {
    try runBlarggMemoryDmg(rom_dir ++ "oam_bug/oam_bug.gb");
}
