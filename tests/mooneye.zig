//! Harnais pour les ROMs de test mooneye (emulator-only/mbc1, mbc2 et mbc5,
//! acceptance/boot_regs-dmgABC, boot_div, boot_hwio, serial/boot_sclk_align,
//! acceptance/timer, et les autres ROMs acceptance qui passent : interruptions,
//! instr/daa, bits, oam_dma, une partie de ppu).
//!
//! Une ROM mooneye signale sa fin en exécutant LD B,B (opcode 0x40). À ce
//! moment, B, C, D, E, H, L valent 3, 5, 8, 13, 21, 34 (Fibonacci) si le
//! test a réussi, 0x42 partout s'il a échoué. `runMooneye` exécute la ROM
//! jusqu'à ce LD B,B ou jusqu'à `max_cycles`. Un bloc `test` par ROM.
//!
//! Les ROMs vivent dans test-roms/mooneye (ignoré par git) : archive
//! mts-20240926-1737-443f6e1 de https://gekkio.fi/files/mooneye-test-suite/,
//! extraite et renommée. Si une ROM manque, son test est sauté, sauf avec
//! `-Drequire-test-roms` (CI) : là, une ROM manquante est une erreur.

const std = @import("std");
const gb = @import("gb");
const build_options = @import("build_options");

const rom_dir = "test-roms/mooneye/";

/// Délai maximal en M-cycles (~1,05 million par seconde émulée). Les ROMs
/// mbc1, mbc2 et mbc5 finissent en bien moins d'une seconde émulée.
const max_cycles: u64 = 50_000_000;

/// Opcode de LD B,B, le « point d'arrêt » des ROMs mooneye.
const ld_b_b = 0x40;

const Outcome = enum { passed, failed, timeout, cpu_error };

fn runMooneye(path: []const u8) !void {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const rom = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 * 1024 * 1024 + 1)) catch |err| switch (err) {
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
    const cpu = &gameboy.cpu;

    var cycles: u64 = 0;
    const outcome: Outcome = while (cycles < max_cycles) {
        // LD B,B ne change aucun registre : on peut juger avant de
        // l'exécuter. Pendant un HALT, l'octet en PC n'est pas exécuté.
        if (!cpu.halted and gameboy.bus.read(cpu.pc) == ld_b_b) {
            const regs = [_]u8{ cpu.b, cpu.c, cpu.d, cpu.e, cpu.h, cpu.l };
            break if (std.mem.eql(u8, &regs, &.{ 3, 5, 8, 13, 21, 34 })) .passed else .failed;
        }
        cycles += gameboy.step();
        if (cpu.locked) {
            std.debug.print("PC={X:0>4} : CPU bloqué par un opcode illégal\n", .{cpu.pc});
            break .cpu_error;
        }
    } else .timeout;

    if (outcome == .passed) return;
    std.debug.print(
        "\n{s} : {s} après {d} M-cycles, PC={X:0>4} B={X:0>2} C={X:0>2} D={X:0>2} E={X:0>2} H={X:0>2} L={X:0>2}\n",
        .{ path, @tagName(outcome), cycles, cpu.pc, cpu.b, cpu.c, cpu.d, cpu.e, cpu.h, cpu.l },
    );
    return error.MooneyeFailed;
}

// Registres laissés par la ROM de boot d'une DMG. La version CGB
// (misc/boot_regs-cgb) n'est pas reprise : sa ROM n'a pas le drapeau GBC,
// elle vérifie donc les registres d'une GBC qui lance un jeu Game Boy
// (mode de compatibilité), cas que Zigboy n'émule pas.
test "boot_regs-dmgABC" {
    try runMooneye(rom_dir ++ "acceptance/boot_regs-dmgABC.gb");
}

// État laissé par la ROM de boot d'une DMG : phase interne de DIV, valeur
// des registres d'E/S, alignement de l'horloge série.
test "boot_div-dmgABCmgb" {
    try runMooneye(rom_dir ++ "acceptance/boot_div-dmgABCmgb.gb");
}
test "boot_hwio-dmgABCmgb" {
    try runMooneye(rom_dir ++ "acceptance/boot_hwio-dmgABCmgb.gb");
}
test "serial boot_sclk_align-dmgABCmgb" {
    try runMooneye(rom_dir ++ "acceptance/serial/boot_sclk_align-dmgABCmgb.gb");
}

// Cartouche multi-jeux MBC1M, reconnue par `Mbc1.isMulticart`.
test "mbc1 multicart_rom_8Mb" {
    try runMooneye(rom_dir ++ "emulator-only/mbc1/multicart_rom_8Mb.gb");
}

test "mbc1 bits_bank1" {
    try runMooneye(rom_dir ++ "emulator-only/mbc1/bits_bank1.gb");
}
test "mbc1 bits_bank2" {
    try runMooneye(rom_dir ++ "emulator-only/mbc1/bits_bank2.gb");
}
test "mbc1 bits_mode" {
    try runMooneye(rom_dir ++ "emulator-only/mbc1/bits_mode.gb");
}
test "mbc1 bits_ramg" {
    try runMooneye(rom_dir ++ "emulator-only/mbc1/bits_ramg.gb");
}
test "mbc1 ram_64kb" {
    try runMooneye(rom_dir ++ "emulator-only/mbc1/ram_64kb.gb");
}
test "mbc1 ram_256kb" {
    try runMooneye(rom_dir ++ "emulator-only/mbc1/ram_256kb.gb");
}
test "mbc1 rom_512kb" {
    try runMooneye(rom_dir ++ "emulator-only/mbc1/rom_512kb.gb");
}
test "mbc1 rom_1Mb" {
    try runMooneye(rom_dir ++ "emulator-only/mbc1/rom_1Mb.gb");
}
test "mbc1 rom_2Mb" {
    try runMooneye(rom_dir ++ "emulator-only/mbc1/rom_2Mb.gb");
}
test "mbc1 rom_4Mb" {
    try runMooneye(rom_dir ++ "emulator-only/mbc1/rom_4Mb.gb");
}
test "mbc1 rom_8Mb" {
    try runMooneye(rom_dir ++ "emulator-only/mbc1/rom_8Mb.gb");
}
test "mbc1 rom_16Mb" {
    try runMooneye(rom_dir ++ "emulator-only/mbc1/rom_16Mb.gb");
}
test "mbc2 bits_ramg" {
    try runMooneye(rom_dir ++ "emulator-only/mbc2/bits_ramg.gb");
}
test "mbc2 bits_romb" {
    try runMooneye(rom_dir ++ "emulator-only/mbc2/bits_romb.gb");
}
test "mbc2 bits_unused" {
    try runMooneye(rom_dir ++ "emulator-only/mbc2/bits_unused.gb");
}
test "mbc2 ram" {
    try runMooneye(rom_dir ++ "emulator-only/mbc2/ram.gb");
}
test "mbc2 rom_512kb" {
    try runMooneye(rom_dir ++ "emulator-only/mbc2/rom_512kb.gb");
}
test "mbc2 rom_1Mb" {
    try runMooneye(rom_dir ++ "emulator-only/mbc2/rom_1Mb.gb");
}
test "mbc2 rom_2Mb" {
    try runMooneye(rom_dir ++ "emulator-only/mbc2/rom_2Mb.gb");
}
test "mbc5 rom_512kb" {
    try runMooneye(rom_dir ++ "emulator-only/mbc5/rom_512kb.gb");
}
test "mbc5 rom_1Mb" {
    try runMooneye(rom_dir ++ "emulator-only/mbc5/rom_1Mb.gb");
}
test "mbc5 rom_2Mb" {
    try runMooneye(rom_dir ++ "emulator-only/mbc5/rom_2Mb.gb");
}
test "mbc5 rom_4Mb" {
    try runMooneye(rom_dir ++ "emulator-only/mbc5/rom_4Mb.gb");
}
test "mbc5 rom_8Mb" {
    try runMooneye(rom_dir ++ "emulator-only/mbc5/rom_8Mb.gb");
}
test "mbc5 rom_16Mb" {
    try runMooneye(rom_dir ++ "emulator-only/mbc5/rom_16Mb.gb");
}
test "mbc5 rom_32Mb" {
    try runMooneye(rom_dir ++ "emulator-only/mbc5/rom_32Mb.gb");
}
test "mbc5 rom_64Mb" {
    try runMooneye(rom_dir ++ "emulator-only/mbc5/rom_64Mb.gb");
}

// acceptance/timer : tout le dossier.
test "timer div_write" {
    try runMooneye(rom_dir ++ "acceptance/timer/div_write.gb");
}
test "timer rapid_toggle" {
    try runMooneye(rom_dir ++ "acceptance/timer/rapid_toggle.gb");
}
test "timer tim00" {
    try runMooneye(rom_dir ++ "acceptance/timer/tim00.gb");
}
test "timer tim00_div_trigger" {
    try runMooneye(rom_dir ++ "acceptance/timer/tim00_div_trigger.gb");
}
test "timer tim01" {
    try runMooneye(rom_dir ++ "acceptance/timer/tim01.gb");
}
test "timer tim01_div_trigger" {
    try runMooneye(rom_dir ++ "acceptance/timer/tim01_div_trigger.gb");
}
test "timer tim10" {
    try runMooneye(rom_dir ++ "acceptance/timer/tim10.gb");
}
test "timer tim10_div_trigger" {
    try runMooneye(rom_dir ++ "acceptance/timer/tim10_div_trigger.gb");
}
test "timer tim11" {
    try runMooneye(rom_dir ++ "acceptance/timer/tim11.gb");
}
test "timer tim11_div_trigger" {
    try runMooneye(rom_dir ++ "acceptance/timer/tim11_div_trigger.gb");
}
test "timer tima_reload" {
    try runMooneye(rom_dir ++ "acceptance/timer/tima_reload.gb");
}
test "timer tima_write_reloading" {
    try runMooneye(rom_dir ++ "acceptance/timer/tima_write_reloading.gb");
}
test "timer tma_write_reloading" {
    try runMooneye(rom_dir ++ "acceptance/timer/tma_write_reloading.gb");
}

// Interruptions et IME : délai d'EI, DI/EI enchaînés, HALT, RETI, IF/IE.
test "ei_sequence" {
    try runMooneye(rom_dir ++ "acceptance/ei_sequence.gb");
}
test "ei_timing" {
    try runMooneye(rom_dir ++ "acceptance/ei_timing.gb");
}
test "rapid_di_ei" {
    try runMooneye(rom_dir ++ "acceptance/rapid_di_ei.gb");
}
test "halt_ime0_ei" {
    try runMooneye(rom_dir ++ "acceptance/halt_ime0_ei.gb");
}
test "halt_ime1_timing" {
    try runMooneye(rom_dir ++ "acceptance/halt_ime1_timing.gb");
}
test "reti_intr_timing" {
    try runMooneye(rom_dir ++ "acceptance/reti_intr_timing.gb");
}
test "if_ie_registers" {
    try runMooneye(rom_dir ++ "acceptance/if_ie_registers.gb");
}

// Instructions et bits non câblés des registres.
test "instr daa" {
    try runMooneye(rom_dir ++ "acceptance/instr/daa.gb");
}
test "bits mem_oam" {
    try runMooneye(rom_dir ++ "acceptance/bits/mem_oam.gb");
}
test "bits reg_f" {
    try runMooneye(rom_dir ++ "acceptance/bits/reg_f.gb");
}
test "bits unused_hwio-GS" {
    try runMooneye(rom_dir ++ "acceptance/bits/unused_hwio-GS.gb");
}

// DMA OAM : copie, lecture de 0xFF46, sources possibles.
test "oam_dma basic" {
    try runMooneye(rom_dir ++ "acceptance/oam_dma/basic.gb");
}
test "oam_dma reg_read" {
    try runMooneye(rom_dir ++ "acceptance/oam_dma/reg_read.gb");
}
test "oam_dma sources-GS" {
    try runMooneye(rom_dir ++ "acceptance/oam_dma/sources-GS.gb");
}

// acceptance/ppu : seulement les ROMs qui passent. Les autres demandent un
// timing au dot près (accès mémoire au bon M-cycle de l'instruction, durée
// du mode 3 selon SCX et les sprites...).
test "ppu stat_lyc_onoff" {
    try runMooneye(rom_dir ++ "acceptance/ppu/stat_lyc_onoff.gb");
}
test "ppu intr_2_mode0_timing" {
    try runMooneye(rom_dir ++ "acceptance/ppu/intr_2_mode0_timing.gb");
}
test "ppu intr_2_mode3_timing" {
    try runMooneye(rom_dir ++ "acceptance/ppu/intr_2_mode3_timing.gb");
}
test "ppu stat_irq_blocking" {
    try runMooneye(rom_dir ++ "acceptance/ppu/stat_irq_blocking.gb");
}
