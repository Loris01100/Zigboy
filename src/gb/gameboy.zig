//! Racine du module `gb` : le cœur de l'émulateur.
//!
//! Ce module ne dépend que de `std` : aucune bibliothèque graphique,
//! aucune fenêtre. Il se teste donc entièrement en headless et pourra
//! plus tard être compilé pour WebAssembly.
//!
//! Les composants (cpu.zig, bus.zig, cartridge.zig, ...) vivent dans ce
//! dossier et sont ré-exportés ici ; `GameBoy` les assemble.

const std = @import("std");

pub const cartridge = @import("cartridge.zig");
pub const Cartridge = cartridge.Cartridge;
pub const bus = @import("bus.zig");
pub const Bus = bus.Bus;
pub const Interrupt = bus.Interrupt;
pub const cpu = @import("cpu.zig");
pub const Cpu = cpu.Cpu;
pub const timer = @import("timer.zig");
pub const Timer = timer.Timer;
pub const ppu = @import("ppu.zig");
pub const Ppu = ppu.Ppu;
pub const apu = @import("apu.zig");
pub const Apu = apu.Apu;
pub const joypad = @import("joypad.zig");
pub const Joypad = joypad.Joypad;
pub const state = @import("state.zig");
pub const model = @import("model.zig");
pub const Model = model.Model;
pub const ppm = @import("ppm.zig");
pub const writePpm = ppm.writePpm;

/// La machine complète : le CPU et le bus, qui porte la mémoire et les
/// périphériques (timer sur 0xFF04..0xFF07, PPU, APU, port série, IF/IE...).
///
/// Le bus pèse plusieurs dizaines de Kio : allouer le `GameBoy` sur le
/// tas (ou en global) plutôt que sur une petite pile.
pub const GameBoy = struct {
    cpu: Cpu,
    bus: Bus,

    /// Une Game Boy (DMG), quel que soit le jeu.
    pub fn init(cart: Cartridge) GameBoy {
        return initModel(cart, .dmg);
    }

    /// Une machine du modèle `which`, souvent `Model.detect` appliqué à
    /// l'octet 0x0143 de la cartouche. Les registres sont ceux que laisse
    /// la ROM de boot. Le modèle se relit ensuite dans `bus.model`.
    pub fn initModel(cart: Cartridge, which: Model) GameBoy {
        var b = Bus.init(cart);
        b.model = which;
        b.ppu.cgb = which == .cgb;
        b.apu.cgb = which == .cgb;
        // Compteur interne du timer laissé par la ROM de boot d'une DMG
        // (révisions A, B, C et MGB) quand le CPU arrive en 0x0100. Il
        // fixe DIV et la phase de l'horloge série (mooneye
        // boot_div-dmgABCmgb, boot_hwio-dmgABCmgb,
        // serial/boot_sclk_align-dmgABCmgb).
        if (which == .dmg) b.timer.counter = 0xABCC;
        // La ROM de boot finit pendant une trame : l'interruption VBlank
        // est déjà demandée dans IF (IF lu 0xE1).
        b.if_ = Interrupt.vblank.mask();
        return .{ .cpu = Cpu.initModel(which), .bus = b };
    }

    /// Exécute une instruction (ou un M-cycle de HALT, ou la prise en
    /// charge d'une interruption) puis fait avancer les périphériques
    /// d'autant. Renvoie le nombre de M-cycles écoulés.
    ///
    /// Les interruptions levées pendant ce tick (débordement de TIMA...)
    /// sont dans IF : le CPU les verra au début du `step` suivant.
    ///
    /// Tant que le HDMA bloque le CPU, chaque appel ne fait passer qu'un
    /// M-cycle, sans instruction.
    pub fn step(self: *GameBoy) u8 {
        if (self.bus.dma_stall > 0) {
            self.bus.dma_stall -= 1;
            self.bus.tick(1);
            return 1;
        }
        const m_cycles = self.cpu.step(&self.bus);
        self.bus.tick(m_cycles);
        return m_cycles;
    }

    // --- Sauvegardes d'état ----------------------------------------------
    // Fichier : "ZGBS", version (u16), CRC-32 de la ROM (u32), modèle
    // (u8), puis le CPU, le bus, et enfin ce qu'a ajouté la GBC : la pause
    // du changement de vitesse (u16) et `Bus.serializeCgb`, puis l'horloge
    // de la cartouche s'il y en a une, le blocage du CPU par un opcode
    // illégal (bool, version 6), et enfin le rechargement de TIMA en
    // attente ou en cours et le bit LY = LYC de STAT (3 bool, version 7),
    // puis les bits restants du transfert série (u4, version 8)
    // (voir les `serialize` de chaque composant et state.zig).
    //
    // La version 7, sans ce dernier octet, se charge encore : aucun
    // transfert série n'est en cours (avant la version 8, il finissait
    // dès l'écriture dans SC). La version 6, sans ces trois bool, se charge encore : aucun
    // rechargement de TIMA n'est en cours et le bit LY = LYC est
    // recalculé. La version 5, sans le blocage, aussi : le CPU n'est
    // alors pas bloqué. La version 4, sans l'horloge, aussi : l'horloge
    // garde alors son heure actuelle. La version 3, sans modèle ni partie GBC,
    // aussi, mais seulement en mode DMG : en GBC, il manquerait la vitesse
    // et le HDMA.
    // Comme pour le .sav, le cœur ne touche pas au disque : le frontend
    // fournit où écrire et les octets à relire.

    /// Écrit tout l'état de la machine dans `w`. À appeler entre deux
    /// `step` : un état est toujours pris à la frontière d'une instruction.
    pub fn saveState(self: *const GameBoy, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(state.magic);
        try w.writeInt(u16, state.version, .little);
        try w.writeInt(u32, self.bus.cart.romCrc(), .little);
        try state.write(w, &self.bus.model);
        try self.cpu.serialize(w);
        try self.bus.serialize(w);
        try state.write(w, &self.cpu.speed_switch_pause);
        try self.bus.serializeCgb(w);
        try self.bus.cart.serializeRtc(w);
        try state.write(w, &self.cpu.locked);
        try state.write(w, &self.bus.timer.reload_pending);
        try state.write(w, &self.bus.timer.reloading);
        try state.write(w, &self.bus.ppu.lyc_match);
        try state.write(w, &self.bus.serial_bits);
    }

    /// Recharge un état écrit par `saveState`. Tout ou rien : en cas
    /// d'erreur, la machine est intacte. Le décodage se fait dans une
    /// copie (allouée avec `gpa`), recopiée seulement s'il réussit.
    /// Les touches appuyées et la sortie audio ne sont pas touchées.
    pub fn loadState(self: *GameBoy, gpa: std.mem.Allocator, bytes: []const u8) LoadStateError!void {
        var r: std.Io.Reader = .fixed(bytes);
        const head = r.take(state.magic.len) catch return error.NotAState;
        if (!std.mem.eql(u8, head, state.magic)) return error.NotAState;
        const version = try r.takeInt(u16, .little);
        if (version < 3 or version > state.version) return error.UnsupportedVersion;
        if (try r.takeInt(u32, .little) != self.bus.cart.romCrc()) return error.WrongRom;
        if (version == 3) {
            if (self.bus.model != .dmg) return error.UnsupportedVersion;
        } else {
            var saved_model: Model = undefined;
            try state.read(&r, &saved_model);
            if (saved_model != self.bus.model) return error.WrongModel;
        }

        const next = try gpa.create(GameBoy);
        defer gpa.destroy(next);
        next.* = self.*;
        try next.cpu.deserialize(&r);
        try next.bus.deserialize(&r);
        // En version 3 (DMG seulement), ces champs gardent leur valeur :
        // celle par défaut, qu'ils ne quittent jamais en mode DMG.
        if (version != 3) {
            try state.read(&r, &next.cpu.speed_switch_pause);
            try next.bus.deserializeCgb(&r);
        }
        // Avant la version 5, l'horloge de la cartouche n'était pas
        // sauvée : elle garde son heure actuelle.
        if (version >= 5) try next.bus.cart.deserializeRtc(&r);
        // Avant la version 6, un opcode illégal arrêtait l'émulateur au
        // lieu de bloquer le CPU : un état sauvé ne pouvait pas l'être.
        next.cpu.locked = false;
        if (version >= 6) try state.read(&r, &next.cpu.locked);
        // Avant la version 7, le débordement de TIMA rechargeait TMA tout
        // de suite (rien en attente) et le bit LY = LYC n'était pas gardé :
        // on le recalcule, comme si l'écran était allumé.
        next.bus.timer.reload_pending = false;
        next.bus.timer.reloading = false;
        next.bus.ppu.lyc_match = next.bus.ppu.ly == next.bus.ppu.lyc;
        if (version >= 7) {
            try state.read(&r, &next.bus.timer.reload_pending);
            try state.read(&r, &next.bus.timer.reloading);
            try state.read(&r, &next.bus.ppu.lyc_match);
        }
        // Avant la version 8, un transfert série finissait dès l'écriture
        // dans SC : aucun n'était en cours.
        next.bus.serial_bits = 0;
        if (version >= 8) try state.read(&r, &next.bus.serial_bits);
        if (next.bus.serial_bits > 8) return error.InvalidState;
        if (r.bufferedLen() != 0) return error.InvalidState; // octets en trop
        self.* = next.*;
    }
};

pub const LoadStateError = state.ReadError || std.mem.Allocator.Error || error{
    /// Le fichier ne commence pas par "ZGBS".
    NotAState,
    /// Écrit par une autre version du format.
    UnsupportedVersion,
    /// Écrit pour une autre ROM.
    WrongRom,
    /// Écrit dans un autre modèle (DMG ou GBC) : l'option `modele` a
    /// changé depuis.
    WrongModel,
};

/// ROM ONLY de 32 Kio : `program` en 0x0100, le reste à 0 (NOP).
fn testRom(buf: *[32 * 1024]u8, program: []const u8) !Cartridge {
    @memset(buf, 0);
    @memcpy(buf[0x0100..][0..program.len], program);
    buf[0x014D] = cartridge.computeChecksum(buf);
    return Cartridge.init(buf);
}

test "step : exécute une instruction et fait avancer le timer d'autant" {
    var buf: [32 * 1024]u8 = undefined;
    // 0x0100 : NOP. 0x0101 : JP 0x0101 (4 M-cycles), en boucle.
    var gameboy = GameBoy.init(try testRom(&buf, &.{ 0x00, 0xC3, 0x01, 0x01 }));
    gameboy.bus.timer.counter = 0; // au lieu de la valeur laissée par le boot

    try std.testing.expectEqual(@as(u8, 1), gameboy.step());
    try std.testing.expectEqual(@as(u16, 0x0101), gameboy.cpu.pc);
    try std.testing.expectEqual(@as(u16, 4), gameboy.bus.timer.counter);

    // DIV avance tous les 64 M-cycles : 1 + 15 × 4 = 61, puis 65.
    for (0..15) |_| try std.testing.expectEqual(@as(u8, 4), gameboy.step());
    try std.testing.expectEqual(@as(u8, 0), gameboy.bus.read(0xFF04));
    _ = gameboy.step();
    try std.testing.expectEqual(@as(u8, 1), gameboy.bus.read(0xFF04));
}

test "step : le HDMA général bloque le CPU, le reste de la machine tourne" {
    var buf: [32 * 1024]u8 = undefined;
    // 0x0100 : LD A,0x00 ; LDH (0x55),A (copie d'un bloc) ; NOP.
    var gameboy = GameBoy.initModel(try testRom(&buf, &.{ 0x3E, 0x00, 0xE0, 0x55, 0x00 }), .cgb);
    _ = gameboy.step();
    try std.testing.expectEqual(@as(u8, 3), gameboy.step());
    const counter = gameboy.bus.timer.counter;
    for (0..8) |_| try std.testing.expectEqual(@as(u8, 1), gameboy.step());
    try std.testing.expectEqual(@as(u16, 0x0104), gameboy.cpu.pc);
    try std.testing.expectEqual(counter +% 8 * 4, gameboy.bus.timer.counter);
    _ = gameboy.step();
    try std.testing.expectEqual(@as(u16, 0x0105), gameboy.cpu.pc);
}

test "step : le débordement de TIMA réveille HALT et déclenche l'interruption" {
    var buf: [32 * 1024]u8 = undefined;
    // EI ; HALT. Le timer (TAC=0x05 : +1 tous les 4 M-cycles) part de
    // TIMA=0xFF : il déborde vite et doit faire sauter le CPU en 0x0050.
    var gameboy = GameBoy.init(try testRom(&buf, &.{ 0xFB, 0x76 }));
    gameboy.bus.write(0xFFFF, Interrupt.timer.mask());
    gameboy.bus.write(0xFF05, 0xFF);
    gameboy.bus.write(0xFF07, 0x05);

    var steps: u32 = 0;
    while (gameboy.cpu.pc != 0x0050) : (steps += 1) {
        if (steps == 100) return error.TestUnexpectedResult;
        _ = gameboy.step();
    }
    try std.testing.expect(!gameboy.cpu.ime);
    try std.testing.expectEqual(@as(u8, 0), gameboy.bus.if_ & Interrupt.timer.mask());
}

test "joypad : une touche réveille HALT et l'interruption saute en 0x0060" {
    var buf: [32 * 1024]u8 = undefined;
    // EI ; HALT, puis NOP.
    var gameboy = GameBoy.init(try testRom(&buf, &.{ 0xFB, 0x76 }));
    gameboy.bus.write(0xFFFF, Interrupt.joypad.mask());
    gameboy.bus.write(0xFF00, 0x10); // boutons sélectionnés

    for (0..2) |_| _ = gameboy.step(); // EI, HALT
    for (0..10) |_| _ = gameboy.step();
    try std.testing.expect(gameboy.cpu.halted);

    gameboy.bus.setButton(.b, true);
    _ = gameboy.step();
    try std.testing.expect(!gameboy.cpu.halted);
    try std.testing.expectEqual(@as(u16, 0x0060), gameboy.cpu.pc);
}

test "joypad : STOP dort jusqu'à l'appui d'une touche, même avec IE = 0" {
    var buf: [32 * 1024]u8 = undefined;
    // STOP 00 ; INC A.
    var gameboy = GameBoy.init(try testRom(&buf, &.{ 0x10, 0x00, 0x3C }));
    gameboy.bus.write(0xFF00, 0x20); // croix sélectionnée
    for (0..20) |_| _ = gameboy.step(); // DIV avance pendant ce temps
    try std.testing.expect(gameboy.cpu.stopped);
    try std.testing.expectEqual(@as(u16, 0x0102), gameboy.cpu.pc);

    // Une touche d'un groupe non sélectionné ne réveille pas STOP.
    gameboy.bus.setButton(.a, true);
    _ = gameboy.step();
    try std.testing.expect(gameboy.cpu.stopped);

    gameboy.bus.setButton(.up, true);
    const a = gameboy.cpu.a;
    _ = gameboy.step(); // réveil puis INC A
    try std.testing.expect(!gameboy.cpu.stopped);
    try std.testing.expectEqual(a +% 1, gameboy.cpu.a);
}

test "STOP remet DIV à 0" {
    var buf: [32 * 1024]u8 = undefined;
    var gameboy = GameBoy.init(try testRom(&buf, &.{ 0x10, 0x00 }));
    gameboy.bus.timer.counter = 0x1234;
    _ = gameboy.step();
    try std.testing.expect(gameboy.cpu.stopped);
    try std.testing.expectEqual(@as(u8, 0), gameboy.bus.read(0xFF04));
}

/// État sérialisé, dans un tableau alloué avec `testing.allocator`.
fn saveToSlice(gameboy: *const GameBoy) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try gameboy.saveState(&out.writer);
    return out.toOwnedSlice();
}

test "save state : recharger puis rejouer redonne exactement le même état" {
    const allocator = std.testing.allocator;
    var buf: [32 * 1024]u8 = undefined;
    // LD HL,0xC000 ; boucle : INC A ; LD (HL+),A ; JR boucle.
    // Écrit partout (WRAM, puis E/S, VRAM...) : de quoi remuer la machine.
    const cart = try testRom(&buf, &.{ 0x21, 0x00, 0xC0, 0x3C, 0x22, 0x18, 0xFC });
    var gameboy = GameBoy.init(cart);
    gameboy.bus.write(0xFF07, 0x05); // timer actif
    for (0..5000) |_| _ = gameboy.step();

    const saved = try saveToSlice(&gameboy);
    defer allocator.free(saved);
    for (0..20000) |_| _ = gameboy.step();
    const after_run = try saveToSlice(&gameboy);
    defer allocator.free(after_run);

    try gameboy.loadState(allocator, saved);
    const reloaded = try saveToSlice(&gameboy);
    defer allocator.free(reloaded);
    try std.testing.expectEqualSlices(u8, saved, reloaded);

    for (0..20000) |_| _ = gameboy.step();
    const replayed = try saveToSlice(&gameboy);
    defer allocator.free(replayed);
    try std.testing.expectEqualSlices(u8, after_run, replayed);
}

test "save state : RAM et registres d'une cartouche MBC1" {
    const allocator = std.testing.allocator;
    var buf: [64 * 1024]u8 = undefined;
    @memset(&buf, 0);
    buf[0x0147] = 0x03; // MBC1+RAM+BATTERY
    buf[0x0148] = 0x01; // 64 Kio
    buf[0x0149] = 0x03; // 32 Kio de RAM
    buf[0x014D] = cartridge.computeChecksum(&buf);
    var gameboy = GameBoy.init(try Cartridge.init(&buf));
    gameboy.bus.write(0x0000, 0x0A); // RAM activée
    gameboy.bus.write(0x4000, 0x02); // banque RAM 2 (mode 1)
    gameboy.bus.write(0x6000, 0x01);
    gameboy.bus.write(0xA123, 0x42);

    const saved = try saveToSlice(&gameboy);
    defer allocator.free(saved);
    gameboy.bus.write(0xA123, 0x00);
    gameboy.bus.write(0x4000, 0x00);
    gameboy.bus.write(0x0000, 0x00); // RAM désactivée

    try gameboy.loadState(allocator, saved);
    try std.testing.expectEqual(@as(u8, 0x42), gameboy.bus.read(0xA123));
    try std.testing.expectEqual(@as(u8, 0x42), gameboy.bus.cart.ram()[2 * 0x2000 + 0x123]);
}

test "save state : fichier refusé, machine intacte" {
    const allocator = std.testing.allocator;
    var buf: [32 * 1024]u8 = undefined;
    var gameboy = GameBoy.init(try testRom(&buf, &.{ 0x3C, 0x18, 0xFD })); // INC A en boucle
    const saved = try saveToSlice(&gameboy);
    defer allocator.free(saved);
    for (0..100) |_| _ = gameboy.step();
    const before = try saveToSlice(&gameboy);
    defer allocator.free(before);

    try std.testing.expectError(error.NotAState, gameboy.loadState(allocator, "pas un état"));
    try std.testing.expectError(error.NotAState, gameboy.loadState(allocator, ""));
    // Tronqué au milieu du bus.
    try std.testing.expectError(error.EndOfStream, gameboy.loadState(allocator, saved[0 .. saved.len / 2]));
    // Un octet de trop.
    const longer = try std.mem.concat(allocator, u8, &.{ saved, &.{0} });
    defer allocator.free(longer);
    try std.testing.expectError(error.InvalidState, gameboy.loadState(allocator, longer));
    // Une autre version du format.
    const old = try allocator.dupe(u8, saved);
    defer allocator.free(old);
    old[4] +%= 1;
    try std.testing.expectError(error.UnsupportedVersion, gameboy.loadState(allocator, old));

    const after = try saveToSlice(&gameboy);
    defer allocator.free(after);
    try std.testing.expectEqualSlices(u8, before, after);

    // Une autre ROM (un octet de programme différent) : refusé aussi.
    var other_buf: [32 * 1024]u8 = undefined;
    var other = GameBoy.init(try testRom(&other_buf, &.{ 0x04, 0x18, 0xFD })); // INC B
    try std.testing.expectError(error.WrongRom, other.loadState(allocator, saved));
}

test "save state GBC : vitesse, HDMA, banques, palettes et OPRI rechargés" {
    const allocator = std.testing.allocator;
    var buf: [32 * 1024]u8 = undefined;
    // INC A ; LD (HL+),A ; JR -4, avec HL en WRAM : écrit sans fin.
    var gameboy = GameBoy.initModel(try testRom(&buf, &.{ 0x21, 0x00, 0xC0, 0x3C, 0x22, 0x18, 0xFC }), .cgb);
    const b = &gameboy.bus;
    b.double_speed = true;
    b.write(0xFF70, 3); // SVBK
    b.write(0xFF4F, 1); // VBK
    b.write(0xFF68, 0x80); // BCPS, auto-incrément
    b.write(0xFF69, 0x1F);
    b.write(0xFF6C, 1); // OPRI
    b.write(0xFF51, 0xC0);
    b.write(0xFF52, 0x00);
    b.write(0xFF53, 0x08);
    b.write(0xFF54, 0x00);
    b.write(0xFF55, 0x85); // H-Blank, 6 blocs
    for (0..200) |_| _ = gameboy.step();
    try std.testing.expect(b.hdma.active); // encore des blocs à copier

    const saved = try saveToSlice(&gameboy);
    defer allocator.free(saved);
    for (0..20000) |_| _ = gameboy.step();
    const after_run = try saveToSlice(&gameboy);
    defer allocator.free(after_run);
    try std.testing.expect(!b.hdma.active);

    try gameboy.loadState(allocator, saved);
    try std.testing.expect(b.double_speed);
    try std.testing.expect(b.hdma.active);
    try std.testing.expectEqual(@as(u8, 0xFB), b.read(0xFF70));
    try std.testing.expectEqual(@as(u8, 0xFF), b.read(0xFF4F));
    try std.testing.expectEqual(@as(u8, 0xFF), b.read(0xFF6C));
    try std.testing.expectEqual(@as(u8, 0xC1), b.read(0xFF68)); // auto-incrément, index 1

    // La suite est identique, copie HDMA comprise.
    for (0..20000) |_| _ = gameboy.step();
    const replayed = try saveToSlice(&gameboy);
    defer allocator.free(replayed);
    try std.testing.expectEqualSlices(u8, after_run, replayed);
}

test "save state : un état GBC refusé en DMG, et inversement" {
    const allocator = std.testing.allocator;
    var buf: [32 * 1024]u8 = undefined;
    const cart = try testRom(&buf, &.{ 0x3C, 0x18, 0xFD });
    var color = GameBoy.initModel(cart, .cgb);
    var mono = GameBoy.initModel(cart, .dmg);
    const color_state = try saveToSlice(&color);
    defer allocator.free(color_state);
    const mono_state = try saveToSlice(&mono);
    defer allocator.free(mono_state);
    try std.testing.expectError(error.WrongModel, mono.loadState(allocator, color_state));
    try std.testing.expectError(error.WrongModel, color.loadState(allocator, mono_state));
    try std.testing.expectEqual(Model.dmg, mono.bus.model);
}

test "save state : la version 3 se charge encore, en DMG seulement" {
    const allocator = std.testing.allocator;
    var buf: [32 * 1024]u8 = undefined;
    const cart = try testRom(&buf, &.{ 0x3C, 0x18, 0xFD }); // INC A en boucle
    var gameboy = GameBoy.init(cart);
    for (0..100) |_| _ = gameboy.step();
    const saved = try saveToSlice(&gameboy);
    defer allocator.free(saved);

    // Le même état en version 3 : sans l'octet du modèle (après le CRC,
    // en 10) ni la partie GBC de la fin, ni le blocage du CPU (v6), ni
    // les 3 bool de la version 7, ni le transfert série (v8).
    const header = 4 + 2 + 4;
    const cgb_tail = 2 + 1 + 1 + 1 + (2 + 2 + 1 + 1) + 2 + 1 + 1 + 3 + 1; // + locked (v6), + v7, + v8
    const v3 = try std.mem.concat(allocator, u8, &.{ saved[0..header], saved[header + 1 .. saved.len - cgb_tail] });
    defer allocator.free(v3);
    std.mem.writeInt(u16, v3[4..6], 3, .little);

    const a = gameboy.cpu.a;
    for (0..100) |_| _ = gameboy.step();
    try gameboy.loadState(allocator, v3);
    try std.testing.expectEqual(a, gameboy.cpu.a);
    const reloaded = try saveToSlice(&gameboy);
    defer allocator.free(reloaded);
    try std.testing.expectEqualSlices(u8, saved, reloaded);

    var color = GameBoy.initModel(cart, .cgb);
    try std.testing.expectError(error.UnsupportedVersion, color.loadState(allocator, v3));
}

test "save state : double vitesse en DMG ou HDMA hors VRAM refusés" {
    const allocator = std.testing.allocator;
    var buf: [32 * 1024]u8 = undefined;
    const cart = try testRom(&buf, &.{ 0x3C, 0x18, 0xFD });
    var mono = GameBoy.init(cart);
    const saved = try saveToSlice(&mono);
    defer allocator.free(saved);
    // Fin du fichier : pause (2), double_speed, speed_switch_armed,
    // apu_half_cycle, hdma (src 2, dst 2, length, active), dma_stall (2), opri,
    // puis locked, les 3 bool de la version 7 et le transfert série (v8).
    const bad = try allocator.dupe(u8, saved);
    defer allocator.free(bad);
    bad[bad.len - 17] = 1; // double_speed
    try std.testing.expectError(error.InvalidState, mono.loadState(allocator, bad));

    var color = GameBoy.initModel(cart, .cgb);
    const color_state = try saveToSlice(&color);
    defer allocator.free(color_state);
    const bad_dst = try allocator.dupe(u8, color_state);
    defer allocator.free(bad_dst);
    std.mem.writeInt(u16, bad_dst[bad_dst.len - 12 ..][0..2], 0xA000, .little); // hdma.dst
    try std.testing.expectError(error.InvalidState, color.loadState(allocator, bad_dst));
}

/// MBC3 + horloge + RAM + pile (type 0x10) de 32 Kio : `program` en
/// 0x0100, le reste à 0 (NOP).
fn testRtcRom(buf: *[32 * 1024]u8, program: []const u8) !Cartridge {
    @memset(buf, 0);
    @memcpy(buf[0x0100..][0..program.len], program);
    buf[0x0147] = 0x10;
    buf[0x0149] = 0x03; // 32 Kio de RAM
    buf[0x014D] = cartridge.computeChecksum(buf);
    return Cartridge.init(buf);
}

test "horloge de la cartouche : une seconde de temps émulé, aussi en double vitesse" {
    var buf: [32 * 1024]u8 = undefined;
    const cart = try testRtcRom(&buf, &.{});
    for ([_]bool{ false, true }) |double_speed| {
        var gameboy = GameBoy.initModel(cart, .cgb);
        gameboy.bus.double_speed = double_speed;
        // Une seconde = 4 Mio dots = 1 Mio M-cycles (2 Mio en double vitesse).
        const m_cycles: u32 = if (double_speed) 2 * 1024 * 1024 else 1024 * 1024;
        for (0..m_cycles / 128 - 1) |_| gameboy.bus.tick(128);
        gameboy.bus.tick(127);
        try std.testing.expectEqual(0, gameboy.bus.cart.mbc3.rtc.live.seconds);
        gameboy.bus.tick(1);
        try std.testing.expectEqual(1, gameboy.bus.cart.mbc3.rtc.live.seconds);
    }
}

test "save state : l'horloge de la cartouche est sauvée, la version 4 la garde" {
    const allocator = std.testing.allocator;
    var buf: [32 * 1024]u8 = undefined;
    const cart = try testRtcRom(&buf, &.{ 0x3C, 0x18, 0xFD }); // INC A en boucle
    var gameboy = GameBoy.init(cart);
    const clock = &gameboy.bus.cart.mbc3.rtc;
    clock.live = .{ .seconds = 7, .minutes = 8, .hours = 9, .days = 300 };
    clock.subsecond = 1234;
    for (0..100) |_| _ = gameboy.step();
    const live = clock.live;
    const subsecond = clock.subsecond;
    const saved = try saveToSlice(&gameboy);
    defer allocator.free(saved);

    clock.* = .{};
    try gameboy.loadState(allocator, saved);
    try std.testing.expectEqual(live, clock.live);
    try std.testing.expectEqual(subsecond, clock.subsecond);

    // Le même état en version 4 : sans l'horloge à la fin. Elle garde
    // l'heure qu'elle a au moment du chargement.
    // Deux fois les registres (secondes, minutes, heures, jours sur 2
    // octets, halt, retenue), latch_last, subsecond.
    const rtc_size = 2 * 7 + 1 + 4;
    const locked_size = 1 + 3 + 1; // versions 6, 7 et 8
    const v4 = try allocator.dupe(u8, saved[0 .. saved.len - rtc_size - locked_size]);
    defer allocator.free(v4);
    std.mem.writeInt(u16, v4[4..6], 4, .little);
    clock.live = .{ .hours = 20 };
    try gameboy.loadState(allocator, v4);
    try std.testing.expectEqual(cartridge.rtc.Registers{ .hours = 20 }, clock.live);
    // La version 5 tronquée de la même façon est refusée.
    try std.testing.expectError(error.EndOfStream, gameboy.loadState(allocator, saved[0 .. saved.len - rtc_size - locked_size]));
}

test "opcode illégal : le CPU se bloque, le reste de la machine tourne" {
    var buf: [32 * 1024]u8 = undefined;
    // EI ; 0xD3 (n'existe pas) ; INC A, jamais exécuté.
    var gameboy = GameBoy.init(try testRom(&buf, &.{ 0xFB, 0xD3, 0x3C }));
    gameboy.bus.write(0xFFFF, Interrupt.timer.mask());
    gameboy.bus.write(0xFF07, 0x05); // timer actif
    _ = gameboy.step(); // EI
    try std.testing.expectEqual(@as(u8, 1), gameboy.step()); // 0xD3
    try std.testing.expect(gameboy.cpu.locked);

    const a = gameboy.cpu.a;
    const pc = gameboy.cpu.pc;
    const div = gameboy.bus.read(0xFF04);
    for (0..1000) |_| try std.testing.expectEqual(@as(u8, 1), gameboy.step());
    // Ni INC A ni l'interruption du timer : le CPU ne bouge plus...
    try std.testing.expectEqual(a, gameboy.cpu.a);
    try std.testing.expectEqual(pc, gameboy.cpu.pc);
    try std.testing.expect(gameboy.cpu.locked);
    // ... mais le timer avance.
    try std.testing.expect(gameboy.bus.read(0xFF04) != div);
}

test "save state : le blocage du CPU est sauvé, la version 5 ne l'a pas" {
    const allocator = std.testing.allocator;
    var buf: [32 * 1024]u8 = undefined;
    var gameboy = GameBoy.init(try testRom(&buf, &.{0xDD})); // opcode illégal
    _ = gameboy.step();
    try std.testing.expect(gameboy.cpu.locked);
    const saved = try saveToSlice(&gameboy);
    defer allocator.free(saved);

    gameboy.cpu.locked = false;
    try gameboy.loadState(allocator, saved);
    try std.testing.expect(gameboy.cpu.locked);

    // Le même état en version 5 : sans l'octet du blocage, ni les 3 de la
    // version 7, ni celui de la version 8. Le CPU repart débloqué, même
    // s'il l'était au moment du chargement.
    const v5 = try allocator.dupe(u8, saved[0 .. saved.len - 5]);
    defer allocator.free(v5);
    std.mem.writeInt(u16, v5[4..6], 5, .little);
    try gameboy.loadState(allocator, v5);
    try std.testing.expect(!gameboy.cpu.locked);

    // Un bool impossible est refusé.
    const bad = try allocator.dupe(u8, saved);
    defer allocator.free(bad);
    bad[bad.len - 5] = 2;
    try std.testing.expectError(error.InvalidState, gameboy.loadState(allocator, bad));
}

test "save state : rechargement de TIMA et bit LY = LYC sauvés, la version 6 ne les a pas" {
    const allocator = std.testing.allocator;
    var buf: [32 * 1024]u8 = undefined;
    var gameboy = GameBoy.init(try testRom(&buf, &.{ 0x18, 0xFE })); // JR -2
    gameboy.bus.timer.reload_pending = true;
    // Écran éteint sur une ligne où LY valait LYC : le bit reste à 1.
    gameboy.bus.write(0xFF40, 0x00);
    gameboy.bus.write(0xFF45, 0x42);
    try std.testing.expect(gameboy.bus.ppu.lyc_match);
    const saved = try saveToSlice(&gameboy);
    defer allocator.free(saved);

    gameboy.bus.timer.reload_pending = false;
    gameboy.bus.ppu.lyc_match = false;
    try gameboy.loadState(allocator, saved);
    try std.testing.expect(gameboy.bus.timer.reload_pending);
    try std.testing.expect(gameboy.bus.ppu.lyc_match);

    // Le même état en version 6 : rien en attente, bit recalculé (LY = 0,
    // LYC = 0x42).
    const v6 = try allocator.dupe(u8, saved[0 .. saved.len - 4]);
    defer allocator.free(v6);
    std.mem.writeInt(u16, v6[4..6], 6, .little);
    try gameboy.loadState(allocator, v6);
    try std.testing.expect(!gameboy.bus.timer.reload_pending);
    try std.testing.expect(!gameboy.bus.ppu.lyc_match);
}

test "save state : transfert série en cours sauvé, la version 7 ne l'a pas" {
    const allocator = std.testing.allocator;
    var buf: [32 * 1024]u8 = undefined;
    var gameboy = GameBoy.init(try testRom(&buf, &.{ 0x18, 0xFE })); // JR -2
    gameboy.bus.write(0xFF02, 0x81);
    for (0..300) |_| _ = gameboy.step();
    const bits = gameboy.bus.serial_bits;
    try std.testing.expect(bits > 0 and bits < 8);
    const saved = try saveToSlice(&gameboy);
    defer allocator.free(saved);

    gameboy.bus.serial_bits = 0;
    try gameboy.loadState(allocator, saved);
    try std.testing.expectEqual(bits, gameboy.bus.serial_bits);

    // Plus de 8 bits restants : impossible.
    const bad = try allocator.dupe(u8, saved);
    defer allocator.free(bad);
    bad[bad.len - 1] = 9;
    try std.testing.expectError(error.InvalidState, gameboy.loadState(allocator, bad));

    // Le même état en version 7 : aucun transfert en cours.
    const v7 = try allocator.dupe(u8, saved[0 .. saved.len - 1]);
    defer allocator.free(v7);
    std.mem.writeInt(u16, v7[4..6], 7, .little);
    try gameboy.loadState(allocator, v7);
    try std.testing.expectEqual(@as(u4, 0), gameboy.bus.serial_bits);
}

test {
    // Inclut les blocs `test` des fichiers ré-exportés par ce module.
    std.testing.refAllDecls(@This());
}
