//! Bus mémoire : aiguille chaque adresse 16 bits vers le bon composant.
//!
//!   0x0000..0x7FFF  ROM de la cartouche
//!   0x8000..0x9FFF  VRAM
//!   0xA000..0xBFFF  RAM de la cartouche (gérée par la cartouche)
//!   0xC000..0xCFFF  WRAM, banque 0
//!   0xD000..0xDFFF  WRAM, banque 1 (1 à 7 sur GBC, choisie par SVBK)
//!   0xE000..0xFDFF  echo RAM (miroir de 0xC000..0xDDFF)
//!   0xFE00..0xFE9F  OAM
//!   0xFEA0..0xFEFF  zone inutilisable
//!   0xFF00..0xFF7F  registres d'E/S (son : 0xFF10..0xFF3F, voir apu.zig)
//!   0xFF80..0xFFFE  HRAM
//!   0xFFFF          IE (interrupt enable)

const std = @import("std");
const state = @import("state.zig");
const cartridge = @import("cartridge.zig");
const Cartridge = cartridge.Cartridge;
const Timer = @import("timer.zig").Timer;
const joypad_mod = @import("joypad.zig");
const Joypad = joypad_mod.Joypad;
const Button = joypad_mod.Button;
const ppu_mod = @import("ppu.zig");
const Ppu = ppu_mod.Ppu;
const Apu = @import("apu.zig").Apu;
const Model = @import("model.zig").Model;

/// Les 5 sources d'interruption, numérotées par leur bit dans IE et IF.
/// Le numéro donne aussi la priorité (0 = la plus prioritaire)
/// et le vecteur : 0x40 + 8 * bit.
pub const Interrupt = enum(u3) {
    vblank = 0,
    lcd_stat = 1,
    timer = 2,
    serial = 3,
    joypad = 4,

    pub fn mask(self: Interrupt) u8 {
        return @as(u8, 1) << @backingInt(self);
    }
};

pub const Bus = struct {
    cart: Cartridge,
    /// Fixé par `GameBoy.initModel`, constant ensuite. Écrit dans les
    /// sauvegardes d'état pour refuser celles d'un autre modèle.
    model: Model = .dmg,
    /// 8 banques de 4 Kio, à la suite. La Game Boy n'utilise que les
    /// banques 0 et 1.
    wram: [wram_bank_size * 8]u8 = @splat(0),
    /// SVBK (0xFF70) : la banque vue en 0xD000..0xDFFF, de 1 à 7. Reste
    /// à 1 en mode DMG, où le registre n'existe pas.
    wram_bank: u3 = 1,
    hram: [0x7F]u8 = @splat(0),
    /// KEY1 (0xFF4D), GBC seulement. Bit 7 : le CPU tourne en double
    /// vitesse (8 MHz au lieu de 4).
    double_speed: bool = false,
    /// KEY1 bit 0 : un changement de vitesse est demandé ; il se fera à la
    /// prochaine instruction STOP (voir `switchSpeed`).
    speed_switch_armed: bool = false,
    /// En double vitesse, l'APU avance d'un M-cycle (de vitesse normale)
    /// tous les deux M-cycles du CPU : le M-cycle en attente.
    apu_half_cycle: u1 = 0,
    /// HDMA (0xFF51..0xFF55), GBC seulement.
    hdma: Hdma = .{},
    /// M-cycles pendant lesquels le HDMA bloque encore le CPU : le
    /// `GameBoy.step` suivant les fait passer avant la prochaine
    /// instruction.
    dma_stall: u16 = 0,
    ie: u8 = 0,
    /// P1/JOYP (0xFF00) : état des touches et sélection du groupe.
    joypad: Joypad = .{},
    /// IF (0xFF0F) : interruptions demandées, une par bit (voir `Interrupt`).
    /// Seuls les 5 bits bas existent ; on les garde masqués ici.
    if_: u8 = 0,
    /// SB (0xFF01) : octet à envoyer sur le port série.
    sb: u8 = 0,
    /// SC (0xFF02) : contrôle du port série (bit 7 = transfert, bit 0 = horloge).
    sc: u8 = 0,
    /// Bits du transfert série en cours (horloge interne) qui restent à
    /// décaler ; 0 = aucun transfert. Sauvé à part (version 8).
    serial_bits: u4 = 0,
    /// Tout ce que le jeu a envoyé sur le port série.
    serial: SerialOutput = .{},
    /// DIV, TIMA, TMA, TAC (0xFF04..0xFF07).
    timer: Timer = .{},
    /// PPU : VRAM, OAM et registres 0xFF40..0xFF4B.
    ppu: Ppu = .{},
    /// APU : le son, registres 0xFF10..0xFF26 et RAM d'onde 0xFF30..0xFF3F.
    apu: Apu = .{},
    /// Imite l'émulateur qui a produit les journaux de Gameboy Doctor
    /// (tests/doctor.zig), au prix de deux écarts avec le vrai matériel :
    /// LY (0xFF44) vaut toujours 0x90, et IF (0xFF0F) se lit sans
    /// ses bits 5 à 7 à 1.
    doctor_mode: bool = false,
    /// Nombre d'accès (lectures et écritures) à des registres d'E/S
    /// pas encore implémentés.
    unimplemented_io_accesses: u64 = 0,

    const wram_bank_size = 0x1000;

    pub fn init(cart: Cartridge) Bus {
        return .{ .cart = cart };
    }

    // --- Sauvegarde d'état (voir state.zig) ----------------------------

    /// Mémoire et registres du bus, puis chaque périphérique. Le port
    /// série (`serial`), `doctor_mode` et le compteur de diagnostic ne
    /// sont pas l'état de la machine : non sauvegardés.
    pub fn serialize(self: *const Bus, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(&self.wram);
        try w.writeAll(&self.hram);
        try w.writeAll(&.{ self.ie, self.if_, self.sb, self.sc, self.wram_bank });
        try self.cart.serialize(w);
        try self.joypad.serialize(w);
        try self.timer.serialize(w);
        try self.ppu.serialize(w);
        try self.apu.serialize(w);
    }

    pub fn deserialize(self: *Bus, r: *std.Io.Reader) state.ReadError!void {
        try r.readSliceAll(&self.wram);
        try r.readSliceAll(&self.hram);
        var regs: [5]u8 = undefined;
        try r.readSliceAll(&regs);
        self.ie, self.if_, self.sb, self.sc, const bank = regs;
        if (bank < 1 or bank > 7) return error.InvalidState;
        self.wram_bank = @intCast(bank);
        try self.cart.deserialize(r);
        try self.joypad.deserialize(r);
        try self.timer.deserialize(r);
        try self.ppu.deserialize(r);
        try self.apu.deserialize(r);
    }

    /// Ce qu'ajoute la version 4 du format, à la fin du fichier : la
    /// vitesse, le HDMA et OPRI. Le modèle est dans l'en-tête (voir
    /// `GameBoy.saveState`).
    pub fn serializeCgb(self: *const Bus, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try state.write(w, &self.double_speed);
        try state.write(w, &self.speed_switch_armed);
        try state.write(w, &self.apu_half_cycle);
        try state.write(w, &self.hdma);
        try state.write(w, &self.dma_stall);
        try state.write(w, &self.ppu.opri);
    }

    /// Relit ce qu'a écrit `serializeCgb`. `model` doit déjà être fixé :
    /// en mode DMG, ni double vitesse ni HDMA.
    pub fn deserializeCgb(self: *Bus, r: *std.Io.Reader) state.ReadError!void {
        try state.read(r, &self.double_speed);
        try state.read(r, &self.speed_switch_armed);
        try state.read(r, &self.apu_half_cycle);
        try state.read(r, &self.hdma);
        try state.read(r, &self.dma_stall);
        try state.read(r, &self.ppu.opri);
        // Les écritures dans HDMA1-4 gardent ces formes ; une autre
        // destination ferait sortir `hdmaBlock` de la VRAM.
        if (self.hdma.src & 0x0F != 0 or self.hdma.dst & 0xE00F != 0x8000) return error.InvalidState;
        if (self.model == .dmg and (self.double_speed or self.speed_switch_armed or self.hdma.active or self.dma_stall != 0))
            return error.InvalidState;
    }

    pub fn read(self: *Bus, addr: u16) u8 {
        return switch (addr) {
            0x0000...0x7FFF => self.cart.read(addr),
            0x8000...0x9FFF => self.ppu.vram[self.ppu.vramIndex(addr)],
            0xA000...0xBFFF => self.cart.read(addr),
            0xC000...0xFDFF => self.wram[self.wramIndex(addr)],
            0xFE00...0xFE9F => self.ppu.oam[addr - 0xFE00],
            0xFEA0...0xFEFF => 0xFF,
            0xFF00...0xFF7F => self.readIo(addr),
            0xFF80...0xFFFE => self.hram[addr - 0xFF80],
            0xFFFF => self.ie,
        };
    }

    /// Lecture par le CPU pendant le M-cycle `m_cycle` de l'instruction en
    /// cours (0 = lecture de l'opcode). Les périphériques n'avancent
    /// qu'après l'instruction entière : DIV est projeté de `m_cycle`
    /// M-cycles en avant pour donner la valeur que voit le vrai CPU
    /// (mooneye boot_div). Le reste se lit comme avec `read`.
    pub fn readAt(self: *Bus, addr: u16, m_cycle: u8) u8 {
        if (addr == 0xFF04) return @truncate((self.timer.counter +% @as(u16, m_cycle) * 4) >> 8);
        return self.read(addr);
    }

    pub fn write(self: *Bus, addr: u16, value: u8) void {
        switch (addr) {
            // Sur ROM : la cartouche décide (ignoré en ROM ONLY,
            // registres de banque pour les MBC).
            0x0000...0x7FFF => self.cart.write(addr, value),
            0x8000...0x9FFF => self.ppu.vram[self.ppu.vramIndex(addr)] = value,
            0xA000...0xBFFF => self.cart.write(addr, value),
            0xC000...0xFDFF => self.wram[self.wramIndex(addr)] = value,
            0xFE00...0xFE9F => self.ppu.oam[addr - 0xFE00] = value,
            0xFEA0...0xFEFF => {},
            0xFF00...0xFF7F => self.writeIo(addr, value),
            0xFF80...0xFFFE => self.hram[addr - 0xFF80] = value,
            0xFFFF => self.ie = value,
        }
    }

    /// Bug de corruption de l'OAM (DMG seulement) : le CPU met `addr` sur
    /// le bus pendant le M-cycle `m_cycle` de l'instruction en cours (0 =
    /// lecture de l'opcode), pour un accès `kind`. Le PPU n'a pas encore
    /// avancé pour cette instruction : la rangée lue est celle du dot
    /// `ppu.dot + 4 × m_cycle` (voir `Ppu.oamBug`).
    pub fn oamBug(self: *Bus, kind: Ppu.OamAccess, addr: u16, m_cycle: u8) void {
        if (self.model != .dmg or addr < 0xFE00 or addr > 0xFEFF) return;
        self.ppu.oamBug(kind, @as(u16, m_cycle) * 4);
    }

    /// Index dans `wram` de l'adresse `addr` (0xC000..0xFDFF, echo RAM
    /// comprise) : 0xC000 et 0xE000 tombent toutes deux sur l'octet 0.
    fn wramIndex(self: *const Bus, addr: u16) usize {
        const offset = addr & 0x1FFF;
        if (offset < wram_bank_size) return offset;
        return @as(usize, self.wram_bank) * wram_bank_size + (offset - wram_bank_size);
    }

    /// Fait avancer les composants (timer, PPU, APU) de `m_cycles`
    /// M-cycles. À appeler après chaque `Cpu.step`.
    ///
    /// En double vitesse, le CPU et le timer vont deux fois plus vite,
    /// mais pas le PPU ni l'APU : un M-cycle ne dure plus que 2 dots.
    pub fn tick(self: *Bus, m_cycles: u8) void {
        const div_before = self.timer.counter;
        if (self.timer.tick(m_cycles)) self.requestInterrupt(.timer);
        // Séquenceur de trames de l'APU : un pas à chaque front descendant
        // du bit 4 de DIV (bit 12 du compteur), soit chaque fois que le
        // compteur passe un multiple de 0x2000 (512 Hz). En double vitesse,
        // DIV va deux fois plus vite : on suit son bit 5 (bit 13 du
        // compteur) pour garder 512 Hz.
        const shift: u4 = if (self.double_speed) 14 else 13;
        const edges = ((self.timer.counter >> shift) -% (div_before >> shift)) & 0x07;
        for (0..edges) |_| self.apu.clockFrameSequencer();
        self.tickSerial(div_before);
        if (self.double_speed) {
            const total = @as(u16, m_cycles) + self.apu_half_cycle;
            self.apu_half_cycle = @intCast(total % 2);
            self.apu.tick(@intCast(total / 2));
        } else self.apu.tick(m_cycles);
        // 4 dots (cycles d'horloge) par M-cycle, 2 en double vitesse.
        const dots: u16 = if (self.double_speed) 2 else 4;
        const irq = self.ppu.tick(@as(u16, m_cycles) * dots);
        self.requestPpuInterrupts(irq);
        // L'horloge de la cartouche a son propre quartz : comme le PPU,
        // elle ne va pas plus vite en double vitesse.
        self.cart.tick(@as(u32, m_cycles) * dots);
        if (irq.hblank and self.hdma.active) self.hdmaBlock();
    }

    /// Horloge série interne : elle est divisée du compteur du timer, donc
    /// alignée sur sa remise à zéro et non sur l'écriture dans SC. Un bit
    /// est décalé à chaque front descendant du bit 8 du compteur (8192 Hz,
    /// un octet en 1024 M-cycles), ou du bit 3 en mode rapide de la GBC
    /// (SC bit 1, 262144 Hz). En double vitesse, le compteur va deux fois
    /// plus vite, l'horloge série aussi. Personne n'est branché : on reçoit
    /// des 1. Après le 8e bit, SC bit 7 retombe et l'interruption Série est
    /// demandée.
    fn tickSerial(self: *Bus, div_before: u16) void {
        if (self.serial_bits == 0) return;
        const shift: u4 = if (self.model == .cgb and self.sc & 0x02 != 0) 4 else 9;
        var edges = ((self.timer.counter >> shift) -% (div_before >> shift)) & 0x07;
        while (edges > 0 and self.serial_bits > 0) : (edges -= 1) {
            self.sb = self.sb << 1 | 1;
            self.serial_bits -= 1;
            if (self.serial_bits == 0) {
                self.sc &= 0x7F;
                self.requestInterrupt(.serial);
            }
        }
    }

    /// Appelée par l'instruction STOP : si KEY1 demande un changement de
    /// vitesse, il a lieu maintenant et `true` est renvoyé (le CPU fait
    /// alors une pause au lieu d'entrer en mode STOP).
    pub fn switchSpeed(self: *Bus) bool {
        if (!self.speed_switch_armed) return false;
        self.speed_switch_armed = false;
        self.double_speed = !self.double_speed;
        self.apu_half_cycle = 0;
        return true;
    }

    /// Le bit du compteur du timer dont le front descendant fait avancer
    /// le séquenceur de l'APU (voir `tick`).
    fn frameSequencerBit(self: *const Bus) u16 {
        return if (self.double_speed) 0x2000 else 0x1000;
    }

    fn requestPpuInterrupts(self: *Bus, irq: ppu_mod.Interrupts) void {
        if (irq.vblank) self.requestInterrupt(.vblank);
        if (irq.stat) self.requestInterrupt(.lcd_stat);
    }

    /// Point d'entrée du frontend : appuie ou relâche une touche, et
    /// demande l'interruption joypad sur un front descendant de P10-P13.
    pub fn setButton(self: *Bus, button: Button, down: bool) void {
        if (self.joypad.setButton(button, down)) self.requestInterrupt(.joypad);
    }

    /// Lève le drapeau d'une interruption dans IF. Appelée par le timer,
    /// le PPU, le joypad... Le CPU décidera de la servir selon IME et IE.
    pub fn requestInterrupt(self: *Bus, interrupt: Interrupt) void {
        self.if_ |= interrupt.mask();
    }

    fn readIo(self: *Bus, addr: u16) u8 {
        return switch (addr) {
            0xFF00 => self.joypad.read(),
            0xFF01 => self.sb,
            // Sur DMG, les bits 1 à 6 de SC n'existent pas et se lisent à 1.
            0xFF02 => self.sc | 0x7E,
            0xFF04...0xFF07 => self.timer.read(addr),
            // Les bits 5 à 7 de IF n'existent pas et se lisent à 1.
            0xFF0F => if (self.doctor_mode) self.if_ else self.if_ | 0xE0,
            0xFF10...0xFF3F => self.apu.read(addr),
            0xFF44 => if (self.doctor_mode) 0x90 else self.ppu.read(addr),
            0xFF40...0xFF43, 0xFF45...0xFF4B => self.ppu.read(addr),
            // Registres de la GBC : absents sur Game Boy, lus 0xFF.
            // Seuls les bits 0 et 7 de KEY1 existent.
            0xFF4D => if (self.model == .cgb) 0x7E | @as(u8, @intFromBool(self.double_speed)) << 7 | @intFromBool(self.speed_switch_armed) else self.unimplementedRead(),
            0xFF4F => if (self.model == .cgb) self.ppu.readVbk() else 0xFF,
            // HDMA1 à HDMA4 sont en écriture seule.
            0xFF51...0xFF54 => if (self.model == .cgb) 0xFF else self.unimplementedRead(),
            0xFF55 => if (self.model == .cgb) self.hdma.readHdma5() else self.unimplementedRead(),
            // Seuls les bits 0 à 2 existent.
            0xFF68...0xFF6B => if (self.model == .cgb) self.ppu.readColorPalette(addr) else 0xFF,
            0xFF6C => if (self.model == .cgb) self.ppu.readOpri() else 0xFF,
            0xFF70 => if (self.model == .cgb) 0xF8 | @as(u8, self.wram_bank) else 0xFF,
            else => self.unimplementedRead(),
        };
    }

    fn unimplementedRead(self: *Bus) u8 {
        self.unimplemented_io_accesses += 1;
        return 0xFF;
    }

    fn writeIo(self: *Bus, addr: u16, value: u8) void {
        switch (addr) {
            0xFF00 => if (self.joypad.write(value)) self.requestInterrupt(.joypad),
            0xFF01 => self.sb = value,
            0xFF02 => {
                self.sc = value;
                // 0x81 = démarrer un transfert (bit 7) avec l'horloge interne
                // (bit 0). On capture l'octet tout de suite ; les 8 bits
                // sont ensuite décalés au rythme de l'horloge série (voir
                // `tickSerial`). Avec l'horloge externe, personne n'est
                // branché : le transfert ne finit jamais.
                if (value & 0x81 == 0x81) {
                    self.serial.push(self.sb);
                    self.serial_bits = 8;
                } else self.serial_bits = 0;
            },
            0xFF04...0xFF07 => {
                // Remettre DIV à 0 quand son bit 4 (5 en double vitesse)
                // vaut 1 est aussi un front descendant pour le séquenceur
                // de l'APU.
                if (addr == 0xFF04 and self.timer.counter & self.frameSequencerBit() != 0) self.apu.clockFrameSequencer();
                self.timer.write(addr, value);
            },
            0xFF0F => self.if_ = value & 0x1F,
            0xFF10...0xFF3F => self.apu.write(addr, value),
            0xFF46 => self.oamDma(value),
            0xFF40...0xFF45, 0xFF47...0xFF4B => self.requestPpuInterrupts(self.ppu.write(addr, value)),
            0xFF4D => if (self.model == .cgb) {
                self.speed_switch_armed = value & 1 != 0;
            } else {
                self.unimplemented_io_accesses += 1;
            },
            0xFF4F => if (self.model == .cgb) self.ppu.writeVbk(value),
            0xFF51...0xFF55 => if (self.model == .cgb) {
                self.writeHdma(addr, value);
            } else {
                self.unimplemented_io_accesses += 1;
            },
            0xFF68...0xFF6B => if (self.model == .cgb) self.ppu.writeColorPalette(addr, value),
            0xFF6C => if (self.model == .cgb) self.ppu.writeOpri(value),
            // Choisir la banque 0 donne la banque 1.
            0xFF70 => if (self.model == .cgb) {
                self.wram_bank = @max(1, @as(u3, @truncate(value)));
            },
            else => self.unimplemented_io_accesses += 1,
        }
    }

    fn writeHdma(self: *Bus, addr: u16, value: u8) void {
        const h = &self.hdma;
        switch (addr) {
            0xFF51 => h.src = @as(u16, value) << 8 | (h.src & 0x00F0),
            // Les 4 bits bas des adresses sont ignorés : on copie des
            // blocs de 16 octets alignés.
            0xFF52 => h.src = (h.src & 0xFF00) | (value & 0xF0),
            // La destination est toujours dans la VRAM (13 bits).
            0xFF53 => h.dst = 0x8000 | @as(u16, value & 0x1F) << 8 | (h.dst & 0x00F0),
            0xFF54 => h.dst = (h.dst & 0xFF00) | (value & 0xF0),
            0xFF55 => {
                // Bit 7 à 0 pendant une copie H-Blank : on l'arrête. Les
                // blocs restants se relisent dans HDMA5.
                if (h.active and value & 0x80 == 0) {
                    h.active = false;
                    return;
                }
                h.length = @truncate(value);
                if (value & 0x80 == 0) {
                    // Mode général : tout, tout de suite.
                    h.active = true;
                    while (h.active) self.hdmaBlock();
                } else {
                    // Mode H-Blank : un bloc à chaque entrée en mode 0.
                    // Écran éteint, il n'y en aura pas : le premier bloc
                    // part tout de suite.
                    h.active = true;
                    if (!self.ppu.enabled()) self.hdmaBlock();
                }
            },
            else => unreachable,
        }
    }

    /// Copie un bloc de 16 octets du HDMA vers la VRAM (banque choisie
    /// par VBK) et bloque le CPU le temps de la copie : 8 M-cycles,
    /// 16 en double vitesse (la copie ne va pas plus vite).
    fn hdmaBlock(self: *Bus) void {
        const h = &self.hdma;
        for (0..16) |i| {
            const offset: u16 = @intCast(i);
            // Au-delà de 0xDFFF, la source retombe sur la RAM de la
            // cartouche (0xA000..0xBFFF), jamais sur l'OAM ni les E/S.
            const src = h.src +% offset;
            const byte = self.read(if (src >= 0xE000) src - 0x4000 else src);
            self.ppu.vram[self.ppu.vramIndex(h.dst + offset)] = byte;
        }
        h.src +%= 16;
        h.dst = 0x8000 | ((h.dst + 16) & 0x1FFF);
        self.dma_stall += if (self.double_speed) 16 else 8;
        if (h.length == 0) h.active = false;
        // 0 devient 0x7F : HDMA5 se lira 0xFF, copie finie.
        h.length -%= 1;
    }

    /// DMA OAM : copie les 160 octets situés à partir de `value << 8`
    /// vers l'OAM. Instantané ici ; le vrai matériel y passe 160 M-cycles.
    fn oamDma(self: *Bus, value: u8) void {
        _ = self.ppu.write(0xFF46, value);
        // Au-delà de 0xDF, le DMA tombe sur la WRAM (comme l'echo RAM),
        // jamais sur l'OAM ni les E/S.
        const page: u16 = if (value >= 0xE0) value - 0x20 else value;
        const src = page << 8;
        for (&self.ppu.oam, 0..) |*byte, i| {
            byte.* = self.read(src + @as(u16, @intCast(i)));
        }
    }
};

/// HDMA : copie de la mémoire vers la VRAM par blocs de 16 octets, en
/// mode général (tout d'un coup) ou H-Blank (un bloc par ligne visible).
pub const Hdma = struct {
    /// Prochaine adresse source (HDMA1-2), multiple de 16.
    src: u16 = 0,
    /// Prochaine adresse de destination (HDMA3-4), de 0x8000 à 0x9FF0.
    dst: u16 = 0x8000,
    /// HDMA5 bits 0-6 : le nombre de blocs restants, moins 1. Vaut 0x7F
    /// quand la copie est finie.
    length: u7 = 0x7F,
    /// Une copie est en cours.
    active: bool = false,

    /// HDMA5 : bit 7 à 0 si une copie H-Blank est en cours, à 1 sinon
    /// (finie ou arrêtée) ; bits 0-6 : `length`. Donc 0xFF une fois finie.
    fn readHdma5(self: *const Hdma) u8 {
        return @as(u8, @intFromBool(!self.active)) << 7 | self.length;
    }
};

/// Tampon de taille fixe qui recueille les octets envoyés sur le port série.
/// Les ROM de test (Blargg) y écrivent leur résultat en texte.
pub const SerialOutput = struct {
    pub const capacity = 4096;

    buf: [capacity]u8 = undefined,
    len: usize = 0,
    /// Octets perdus parce que le tampon était plein.
    dropped: u64 = 0,

    pub fn push(self: *SerialOutput, byte: u8) void {
        if (self.len < capacity) {
            self.buf[self.len] = byte;
            self.len += 1;
        } else {
            self.dropped += 1;
        }
    }

    pub fn slice(self: *const SerialOutput) []const u8 {
        return self.buf[0..self.len];
    }
};

// --- Tests -----------------------------------------------------------------

/// Bus branché sur une ROM ONLY de 32 Kio, toute à 0 sauf le checksum.
fn testBus(buf: *[32 * 1024]u8) !Bus {
    @memset(buf, 0);
    buf[0x014D] = cartridge.computeChecksum(buf);
    return Bus.init(try Cartridge.init(buf));
}

test "echo RAM : une écriture en 0xC010 se relit en 0xE010" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBus(&buf);

    bus.write(0xC010, 0x5A);
    try std.testing.expectEqual(@as(u8, 0x5A), bus.read(0xE010));

    // Et dans l'autre sens.
    bus.write(0xE020, 0xA5);
    try std.testing.expectEqual(@as(u8, 0xA5), bus.read(0xC020));
}

/// Comme `testBus`, mais en mode Game Boy Color.
fn testBusCgb(buf: *[32 * 1024]u8) !Bus {
    var bus = try testBus(buf);
    bus.model = .cgb;
    bus.ppu.cgb = true;
    bus.apu.cgb = true;
    return bus;
}

test "SVBK : 7 banques de WRAM en 0xD000, la banque 0 fixe en 0xC000" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBusCgb(&buf);

    try std.testing.expectEqual(@as(u8, 0xF9), bus.read(0xFF70));
    for (1..8) |bank| {
        bus.write(0xFF70, @intCast(bank));
        bus.write(0xD000, @intCast(0x10 + bank));
        bus.write(0xDFFF, @intCast(0x20 + bank));
    }
    bus.write(0xC000, 0xAA);
    for (1..8) |bank| {
        bus.write(0xFF70, @intCast(bank));
        try std.testing.expectEqual(@as(u8, @intCast(0xF8 | bank)), bus.read(0xFF70));
        try std.testing.expectEqual(@as(u8, @intCast(0x10 + bank)), bus.read(0xD000));
        try std.testing.expectEqual(@as(u8, @intCast(0x20 + bank)), bus.read(0xDFFF));
        try std.testing.expectEqual(@as(u8, 0xAA), bus.read(0xC000));
    }
    try std.testing.expectEqual(@as(u8, 0x17), bus.wram[7 * 0x1000]);
    try std.testing.expectEqual(@as(u64, 0), bus.unimplemented_io_accesses);
}

test "SVBK : 0 choisit la banque 1, seuls les bits 0-2 comptent" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBusCgb(&buf);

    bus.write(0xFF70, 1);
    bus.write(0xD123, 0x42);
    bus.write(0xFF70, 3);
    try std.testing.expectEqual(@as(u8, 0), bus.read(0xD123));
    bus.write(0xFF70, 0);
    try std.testing.expectEqual(@as(u8, 0xF9), bus.read(0xFF70));
    try std.testing.expectEqual(@as(u8, 0x42), bus.read(0xD123));
    bus.write(0xFF70, 0xFA); // bits 0-2 = 2
    try std.testing.expectEqual(@as(u8, 0xFA), bus.read(0xFF70));
}

test "SVBK : l'echo RAM suit la banque choisie" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBusCgb(&buf);

    bus.write(0xFF70, 5);
    bus.write(0xD010, 0x5A);
    try std.testing.expectEqual(@as(u8, 0x5A), bus.read(0xF010));
    bus.write(0xFDFF, 0xA5);
    try std.testing.expectEqual(@as(u8, 0xA5), bus.read(0xDDFF));
    bus.write(0xFF70, 1);
    try std.testing.expectEqual(@as(u8, 0), bus.read(0xF010));
}

test "VBK via le bus : la banque 1 de la VRAM est distincte de la 0" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBusCgb(&buf);

    try std.testing.expectEqual(@as(u8, 0xFE), bus.read(0xFF4F));
    bus.write(0x8000, 0x11);
    bus.write(0xFF4F, 1);
    try std.testing.expectEqual(@as(u8, 0xFF), bus.read(0xFF4F));
    try std.testing.expectEqual(@as(u8, 0), bus.read(0x8000));
    bus.write(0x9FFF, 0x22);
    try std.testing.expectEqual(@as(u8, 0x22), bus.ppu.vram[0x3FFF]);
    bus.write(0xFF4F, 0);
    try std.testing.expectEqual(@as(u8, 0x11), bus.read(0x8000));
    try std.testing.expectEqual(@as(u8, 0), bus.read(0x9FFF));
    try std.testing.expectEqual(@as(u64, 0), bus.unimplemented_io_accesses);
}

test "mode DMG : SVBK et VBK lus 0xFF, écritures sans effet" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBus(&buf);

    bus.write(0xD000, 0x33);
    bus.write(0x8000, 0x44);
    bus.write(0xFF70, 3);
    bus.write(0xFF4F, 1);
    try std.testing.expectEqual(@as(u8, 0xFF), bus.read(0xFF70));
    try std.testing.expectEqual(@as(u8, 0xFF), bus.read(0xFF4F));
    try std.testing.expectEqual(@as(u8, 0x33), bus.read(0xD000));
    try std.testing.expectEqual(@as(u8, 0x44), bus.read(0x8000));
}

test "palettes couleur via le bus : BCPS/BCPD, OCPS/OCPD" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBusCgb(&buf);
    bus.ppu.lcdc = 0; // pas de mode 3 qui bloque l'accès

    bus.write(0xFF68, 0x80);
    bus.write(0xFF69, 0xE0);
    bus.write(0xFF69, 0x03); // palette 0, couleur 0 = vert pur (0x03E0)
    try std.testing.expectEqual(@as(u8, 0xC2), bus.read(0xFF68));
    try std.testing.expectEqual(@as(u15, 0x03E0), bus.ppu.bg_palettes.color(0, 0));

    bus.write(0xFF6A, 0x05);
    bus.write(0xFF6B, 0x5A);
    try std.testing.expectEqual(@as(u8, 0x45), bus.read(0xFF6A));
    try std.testing.expectEqual(@as(u8, 0x5A), bus.read(0xFF6B));
    try std.testing.expectEqual(@as(u64, 0), bus.unimplemented_io_accesses);
}

test "mode DMG : registres de palettes couleur lus 0xFF, écritures sans effet" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBus(&buf);
    bus.ppu.lcdc = 0;

    bus.write(0xFF68, 0x80);
    bus.write(0xFF69, 0x00);
    bus.write(0xFF6A, 0x80);
    bus.write(0xFF6B, 0x12);
    for (0xFF68..0xFF6C) |addr| {
        try std.testing.expectEqual(@as(u8, 0xFF), bus.read(@intCast(addr)));
    }
    try std.testing.expectEqual(@as(u8, 0xFF), bus.ppu.bg_palettes.data[0]);
    try std.testing.expectEqual(@as(u8, 0), bus.ppu.obj_palettes.data[0]);
    try std.testing.expectEqual(@as(u64, 0), bus.unimplemented_io_accesses);
}

test "OPRI : registre GBC, lu 0xFF et sans effet en mode DMG" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBusCgb(&buf);
    try std.testing.expectEqual(@as(u8, 0xFE), bus.read(0xFF6C));
    bus.write(0xFF6C, 1);
    try std.testing.expectEqual(@as(u8, 0xFF), bus.read(0xFF6C));
    try std.testing.expectEqual(@as(u1, 1), bus.ppu.opri);

    var dmg = try testBus(&buf);
    dmg.write(0xFF6C, 1);
    try std.testing.expectEqual(@as(u8, 0xFF), dmg.read(0xFF6C));
    try std.testing.expectEqual(@as(u1, 0), dmg.ppu.opri);
    try std.testing.expectEqual(@as(u64, 0), bus.unimplemented_io_accesses + dmg.unimplemented_io_accesses);
}

test "écriture dans la zone ROM : rien ne change" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBus(&buf);

    const avant = bus.read(0x0150);
    bus.write(0x0150, 0x42);
    try std.testing.expectEqual(avant, bus.read(0x0150));
    try std.testing.expectEqual(@as(u8, 0), buf[0x0150]);
}

test "E/S non implémentées : 0xFF, écriture ignorée, accès comptés" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBus(&buf);

    bus.write(0xFF4D, 0x91);
    try std.testing.expectEqual(@as(u8, 0xFF), bus.read(0xFF4D));
    try std.testing.expectEqual(@as(u64, 2), bus.unimplemented_io_accesses);
}

test "port série : 'P' dans SB puis 0x81 dans SC remplit le tampon" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBus(&buf);

    bus.write(0xFF01, 'P');
    bus.write(0xFF02, 0x81);

    try std.testing.expectEqualStrings("P", bus.serial.slice());
    // Transfert en cours : bit 7 de SC encore à 1 (bits 1-6 lus à 1).
    try std.testing.expectEqual(@as(u8, 0xFF), bus.read(0xFF02));
    // 8 bits à 8192 Hz : 1024 M-cycles au plus, les fronts de l'horloge
    // étant alignés sur le compteur du timer.
    bus.timer.counter = 0;
    for (0..1023) |_| bus.tick(1);
    try std.testing.expectEqual(@as(u8, 0xFF), bus.read(0xFF02));
    try std.testing.expectEqual(@as(u8, 0), bus.if_ & Interrupt.serial.mask());
    bus.tick(1);
    // Transfert terminé : bit 7 retombé, interruption demandée, et SB a
    // reçu des 1 (personne au bout du câble).
    try std.testing.expectEqual(@as(u8, 0x7F), bus.read(0xFF02));
    try std.testing.expect(bus.if_ & Interrupt.serial.mask() != 0);
    try std.testing.expectEqual(@as(u8, 0xFF), bus.read(0xFF01));
    try std.testing.expectEqual(@as(u64, 0), bus.unimplemented_io_accesses);
}

test "port série : sans le bit 7, rien n'est envoyé" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBus(&buf);

    bus.write(0xFF01, 'X');
    bus.write(0xFF02, 0x01);
    try std.testing.expectEqual(@as(usize, 0), bus.serial.len);
    try std.testing.expectEqual(@as(u8, 'X'), bus.read(0xFF01));
}

test "IF : les bits 5-7 se lisent à 1" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBus(&buf);

    try std.testing.expectEqual(@as(u8, 0xE0), bus.read(0xFF0F));
    bus.write(0xFF0F, 0xFF);
    try std.testing.expectEqual(@as(u8, 0xFF), bus.read(0xFF0F));
    try std.testing.expectEqual(@as(u8, 0x1F), bus.if_);
    bus.write(0xFF0F, 0x00);
    try std.testing.expectEqual(@as(u8, 0xE0), bus.read(0xFF0F));
    try std.testing.expectEqual(@as(u64, 0), bus.unimplemented_io_accesses);
}

test "requestInterrupt : lève le bon bit sans toucher aux autres" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBus(&buf);

    bus.requestInterrupt(.timer);
    try std.testing.expectEqual(@as(u8, 0xE4), bus.read(0xFF0F));
    bus.requestInterrupt(.vblank);
    bus.requestInterrupt(.joypad);
    try std.testing.expectEqual(@as(u8, 0xF5), bus.read(0xFF0F));
    // Demander deux fois la même ne change rien.
    bus.requestInterrupt(.timer);
    try std.testing.expectEqual(@as(u8, 0x15), bus.if_);
}

test "timer : débordement de TIMA via le bus -> IF bit 2" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBus(&buf);

    bus.write(0xFF06, 0x10); // TMA
    bus.write(0xFF05, 0xFF); // TIMA
    bus.write(0xFF07, 0x05); // actif, bit 3 : +1 tous les 4 M-cycles
    bus.tick(4); // débordement : TIMA vaut 00 pendant un M-cycle
    try std.testing.expectEqual(@as(u8, 0), bus.if_);
    try std.testing.expectEqual(@as(u8, 0), bus.read(0xFF05));
    bus.tick(1);
    try std.testing.expectEqual(Interrupt.timer.mask(), bus.if_);
    try std.testing.expectEqual(@as(u8, 0x10), bus.read(0xFF05));
    try std.testing.expectEqual(@as(u64, 0), bus.unimplemented_io_accesses);
}

test "joypad : une touche du groupe sélectionné lève IF bit 4, sinon rien" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBus(&buf);
    bus.write(0xFF00, 0x20); // croix sélectionnée

    bus.setButton(.start, true); // groupe boutons : non sélectionné
    try std.testing.expectEqual(@as(u8, 0x00), bus.if_);

    bus.setButton(.right, true);
    try std.testing.expectEqual(@as(u8, 0x10), bus.if_);

    // Start est tenu : sélectionner les boutons crée un front descendant.
    bus.if_ = 0;
    bus.write(0xFF00, 0x10);
    try std.testing.expectEqual(@as(u8, 0x10), bus.if_);
}

test "joypad : 0x20 en 0xFF00 puis lecture -> état de la croix" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBus(&buf);

    _ = bus.joypad.setButton(.left, true);
    _ = bus.joypad.setButton(.a, true); // groupe boutons : invisible ici
    bus.write(0xFF00, 0x20); // bit 4 = 0 : croix sélectionnée
    try std.testing.expectEqual(@as(u8, 0xED), bus.read(0xFF00)); // Gauche = bit 1
    bus.write(0xFF00, 0x10); // bit 5 = 0 : boutons
    try std.testing.expectEqual(@as(u8, 0xDE), bus.read(0xFF00)); // A = bit 0
    try std.testing.expectEqual(@as(u64, 0), bus.unimplemented_io_accesses);
}

test "VRAM et OAM : le bus aiguille vers le PPU" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBus(&buf);

    bus.write(0x8000, 0x12);
    bus.write(0x9FFF, 0x34);
    bus.write(0xFE00, 0x56);
    bus.write(0xFE9F, 0x78);
    try std.testing.expectEqual(@as(u8, 0x12), bus.ppu.vram[0]);
    try std.testing.expectEqual(@as(u8, 0x34), bus.ppu.vram[0x1FFF]);
    try std.testing.expectEqual(@as(u8, 0x56), bus.ppu.oam[0]);
    try std.testing.expectEqual(@as(u8, 0x78), bus.ppu.oam[0x9F]);
    try std.testing.expectEqual(@as(u8, 0x34), bus.read(0x9FFF));
    try std.testing.expectEqual(@as(u8, 0x78), bus.read(0xFE9F));
}

test "VRAM et OAM restent accessibles en mode 3" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBus(&buf);

    bus.tick(25); // dot 100 de la ligne 0
    try std.testing.expectEqual(ppu_mod.Mode.drawing, bus.ppu.mode);
    bus.write(0x8010, 0xAB);
    bus.write(0xFE10, 0xCD);
    try std.testing.expectEqual(@as(u8, 0xAB), bus.read(0x8010));
    try std.testing.expectEqual(@as(u8, 0xCD), bus.read(0xFE10));
}

test "DMA OAM : 0xC1 en 0xFF46 copie 0xC100..0xC19F vers l'OAM" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBus(&buf);

    for (0..0xA0) |i| bus.write(0xC100 + @as(u16, @intCast(i)), @intCast(i ^ 0x5A));
    bus.write(0xC1A0, 0xEE); // juste après : pas copié
    bus.write(0xFF46, 0xC1);
    for (0..0xA0) |i| {
        try std.testing.expectEqual(@as(u8, @intCast(i ^ 0x5A)), bus.ppu.oam[i]);
    }
    try std.testing.expectEqual(@as(u8, 0xC1), bus.read(0xFF46));
    try std.testing.expectEqual(@as(u64, 0), bus.unimplemented_io_accesses);
}

test "DMA OAM : depuis la ROM, et au-delà de 0xDF depuis la WRAM" {
    var buf: [32 * 1024]u8 = undefined;
    @memset(&buf, 0);
    buf[0x4000] = 0x99;
    buf[0x409F] = 0x77;
    buf[0x014D] = cartridge.computeChecksum(&buf);
    var bus = Bus.init(try Cartridge.init(&buf));

    bus.write(0xFF46, 0x40);
    try std.testing.expectEqual(@as(u8, 0x99), bus.ppu.oam[0]);
    try std.testing.expectEqual(@as(u8, 0x77), bus.ppu.oam[0x9F]);

    bus.write(0xDF00, 0x42);
    bus.write(0xFF46, 0xFF);
    try std.testing.expectEqual(@as(u8, 0x42), bus.ppu.oam[0]);
}

test "registres PPU 0xFF42..0xFF4B via le bus" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBus(&buf);

    const addrs = [_]u16{ 0xFF42, 0xFF43, 0xFF45, 0xFF47, 0xFF48, 0xFF49, 0xFF4A, 0xFF4B };
    for (addrs, 0..) |addr, i| {
        const value: u8 = @intCast(0x10 + i);
        bus.write(addr, value);
        try std.testing.expectEqual(value, bus.read(addr));
    }
    try std.testing.expectEqual(@as(u64, 0), bus.unimplemented_io_accesses);
}

test "doctor_mode : LY = 0x90 et IF sans ses bits inutilisés" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBus(&buf);

    try std.testing.expectEqual(@as(u8, 0), bus.read(0xFF44));
    bus.doctor_mode = true;
    try std.testing.expectEqual(@as(u8, 0x90), bus.read(0xFF44));
    bus.requestInterrupt(.timer);
    try std.testing.expectEqual(@as(u8, 0x04), bus.read(0xFF0F));
}

test "PPU : 144 lignes de M-cycles via le bus -> IF bit 0, LY = 144" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBus(&buf);

    // 144 × 456 dots = 16 416 M-cycles.
    for (0..16_415) |_| bus.tick(1);
    try std.testing.expectEqual(@as(u8, 0), bus.if_);
    try std.testing.expectEqual(@as(u8, 143), bus.read(0xFF44));
    bus.tick(1);
    try std.testing.expectEqual(Interrupt.vblank.mask(), bus.if_);
    try std.testing.expectEqual(@as(u8, 144), bus.read(0xFF44));
    try std.testing.expectEqual(@as(u8, 0x81), bus.read(0xFF41) & 0x83);
    try std.testing.expectEqual(@as(u64, 0), bus.unimplemented_io_accesses);
}

test "PPU : STAT LYC via le bus -> IF bit 1" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBus(&buf);

    bus.write(0xFF45, 2);
    bus.write(0xFF41, 0x40);
    try std.testing.expectEqual(@as(u8, 2), bus.read(0xFF45));
    // Ligne 2 = 2 × 456 dots = 228 M-cycles.
    for (0..227) |_| bus.tick(1);
    try std.testing.expectEqual(@as(u8, 0), bus.if_);
    bus.tick(1);
    try std.testing.expectEqual(Interrupt.lcd_stat.mask(), bus.if_);
    try std.testing.expectEqual(@as(u8, 0x04), bus.read(0xFF41) & 0x04);
    // Écrire dans LYC la ligne en cours la relève aussitôt.
    bus.if_ = 0;
    bus.write(0xFF45, 0);
    bus.write(0xFF45, 2);
    try std.testing.expectEqual(Interrupt.lcd_stat.mask(), bus.if_);
    try std.testing.expectEqual(@as(u64, 0), bus.unimplemented_io_accesses);
}

test "APU : le séquenceur avance tous les 2048 M-cycles, au rythme de DIV" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBus(&buf);

    bus.timer.counter = 0;
    bus.write(0xFF26, 0x00);
    bus.write(0xFF26, 0x80); // séquenceur au pas 0
    bus.write(0xFF12, 0xF0);
    bus.write(0xFF11, 0x3F); // longueur 1
    bus.write(0xFF14, 0xC0);
    try std.testing.expectEqual(@as(u8, 0xF1), bus.read(0xFF26));
    // Premier front descendant du bit 12 : compteur à 0x2000.
    for (0..2047) |_| bus.tick(1);
    try std.testing.expectEqual(@as(u8, 0xF1), bus.read(0xFF26));
    bus.tick(1);
    try std.testing.expectEqual(@as(u8, 0xF0), bus.read(0xFF26));
    try std.testing.expectEqual(@as(u64, 0), bus.unimplemented_io_accesses);
}

test "APU : remettre DIV à 0 avec son bit 4 à 1 fait avancer le séquenceur" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBus(&buf);

    bus.write(0xFF26, 0x00);
    bus.write(0xFF26, 0x80);
    bus.timer.counter = 0x0FFC; // bit 12 à 0 : rien
    bus.write(0xFF04, 0);
    try std.testing.expectEqual(@as(u3, 0), bus.apu.frame_step);
    bus.timer.counter = 0x1000; // bit 12 à 1 : un pas
    bus.write(0xFF04, 0);
    try std.testing.expectEqual(@as(u3, 1), bus.apu.frame_step);
}

test "KEY1 : demande de changement de vitesse, faite par switchSpeed" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBusCgb(&buf);

    try std.testing.expectEqual(@as(u8, 0x7E), bus.read(0xFF4D));
    try std.testing.expectEqual(false, bus.switchSpeed()); // rien de demandé
    bus.write(0xFF4D, 0xFF); // seul le bit 0 s'écrit
    try std.testing.expectEqual(@as(u8, 0x7F), bus.read(0xFF4D));
    try std.testing.expectEqual(true, bus.switchSpeed());
    try std.testing.expectEqual(@as(u8, 0xFE), bus.read(0xFF4D));
    // Et retour à la vitesse normale.
    bus.write(0xFF4D, 1);
    try std.testing.expectEqual(true, bus.switchSpeed());
    try std.testing.expectEqual(@as(u8, 0x7E), bus.read(0xFF4D));
    try std.testing.expectEqual(@as(u64, 0), bus.unimplemented_io_accesses);
}

test "double vitesse : le timer suit le CPU, le PPU garde son rythme" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBusCgb(&buf);
    bus.write(0xFF40, 0x91); // écran allumé
    bus.double_speed = true;

    // Une ligne dure 456 dots : 114 M-cycles, 228 en double vitesse.
    for (0..114) |_| bus.tick(1);
    try std.testing.expectEqual(@as(u8, 0), bus.read(0xFF44));
    for (0..114) |_| bus.tick(1);
    try std.testing.expectEqual(@as(u8, 1), bus.read(0xFF44));
    // DIV avance toujours tous les 64 M-cycles du CPU.
    try std.testing.expectEqual(@as(u8, 228 * 4 / 256), bus.read(0xFF04));
}

test "double vitesse : le séquenceur de l'APU avance tous les 4096 M-cycles" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBusCgb(&buf);
    bus.double_speed = true;

    bus.timer.counter = 0;
    bus.write(0xFF26, 0x00);
    bus.write(0xFF26, 0x80);
    for (0..4095) |_| bus.tick(1);
    try std.testing.expectEqual(@as(u3, 0), bus.apu.frame_step);
    bus.tick(1);
    try std.testing.expectEqual(@as(u3, 1), bus.apu.frame_step);

    // Remettre DIV à 0 : front descendant seulement si le bit 13 vaut 1.
    bus.timer.counter = 0x1000;
    bus.write(0xFF04, 0);
    try std.testing.expectEqual(@as(u3, 1), bus.apu.frame_step);
    bus.timer.counter = 0x2000;
    bus.write(0xFF04, 0);
    try std.testing.expectEqual(@as(u3, 2), bus.apu.frame_step);
}

/// Remplit 0xC000.. de `n` octets 0, 1, 2... et programme le HDMA de
/// 0xC000 vers 0x8800.
fn setupHdma(bus: *Bus, n: usize) void {
    for (0..n) |i| bus.write(0xC000 + @as(u16, @intCast(i)), @truncate(i));
    bus.write(0xFF51, 0xC0);
    bus.write(0xFF52, 0x0F); // les 4 bits bas sont ignorés
    bus.write(0xFF53, 0xE8); // les 3 bits hauts aussi : 0x8800
    bus.write(0xFF54, 0x00);
}

test "HDMA général : copie immédiate vers la banque de VBK, CPU bloqué" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBusCgb(&buf);
    setupHdma(&bus, 0x30);
    bus.write(0xFF4F, 1);
    bus.write(0xFF55, 0x02); // 3 blocs
    try std.testing.expectEqual(@as(u8, 0xFF), bus.read(0xFF55));
    try std.testing.expectEqual(@as(u16, 3 * 8), bus.dma_stall);
    for (0..0x30) |i| try std.testing.expectEqual(@as(u8, @truncate(i)), bus.ppu.vram[0x2000 + 0x0800 + i]);
    // Rien dans la banque 0, rien après le dernier bloc.
    try std.testing.expectEqual(@as(u8, 0), bus.ppu.vram[0x0801]);
    try std.testing.expectEqual(@as(u8, 0), bus.ppu.vram[0x2000 + 0x0830]);
    // HDMA1 à HDMA4 se lisent 0xFF.
    try std.testing.expectEqual(@as(u8, 0xFF), bus.read(0xFF51));
}

test "HDMA général : 16 M-cycles par bloc en double vitesse" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBusCgb(&buf);
    bus.double_speed = true;
    setupHdma(&bus, 0x10);
    bus.write(0xFF55, 0x00);
    try std.testing.expectEqual(@as(u16, 16), bus.dma_stall);
}

test "HDMA H-Blank : un bloc par entrée en mode 0, HDMA5 compte les blocs" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBusCgb(&buf);
    bus.write(0xFF40, 0x91); // écran allumé
    setupHdma(&bus, 0x30);
    bus.write(0xFF55, 0x82); // 3 blocs, mode H-Blank
    try std.testing.expectEqual(@as(u8, 0x02), bus.read(0xFF55));
    try std.testing.expectEqual(@as(u8, 0), bus.ppu.vram[0x0801]);

    // Mode 0 de la ligne 0 au dot 252 : 63 M-cycles.
    for (0..62) |_| bus.tick(1);
    try std.testing.expectEqual(@as(u8, 0), bus.ppu.vram[0x0801]);
    bus.tick(1);
    try std.testing.expectEqual(@as(u8, 1), bus.ppu.vram[0x0801]);
    try std.testing.expectEqual(@as(u8, 0), bus.ppu.vram[0x0811]);
    try std.testing.expectEqual(@as(u8, 0x01), bus.read(0xFF55));
    try std.testing.expectEqual(@as(u16, 8), bus.dma_stall);

    // Une ligne plus tard, le deuxième bloc.
    for (0..114) |_| bus.tick(1);
    try std.testing.expectEqual(@as(u8, 0x11), bus.ppu.vram[0x0811]);
    try std.testing.expectEqual(@as(u8, 0x00), bus.read(0xFF55));
    for (0..114) |_| bus.tick(1);
    try std.testing.expectEqual(@as(u8, 0x2F), bus.ppu.vram[0x082F]);
    try std.testing.expectEqual(@as(u8, 0xFF), bus.read(0xFF55));
    // Fini : plus rien n'est copié.
    for (0..114) |_| bus.tick(1);
    try std.testing.expectEqual(@as(u8, 0), bus.ppu.vram[0x0830]);
}

test "HDMA H-Blank : écrire 0 dans le bit 7 de HDMA5 arrête la copie" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBusCgb(&buf);
    bus.write(0xFF40, 0x91);
    setupHdma(&bus, 0x30);
    bus.write(0xFF55, 0x82);
    for (0..63) |_| bus.tick(1); // un bloc
    bus.write(0xFF55, 0x00);
    // Arrêtée : bit 7 à 1, il restait 2 blocs.
    try std.testing.expectEqual(@as(u8, 0x81), bus.read(0xFF55));
    try std.testing.expectEqual(@as(u8, 0), bus.ppu.vram[0x0800]);
    try std.testing.expectEqual(@as(u8, 0x0F), bus.ppu.vram[0x080F]);
    for (0..114) |_| bus.tick(1);
    try std.testing.expectEqual(@as(u8, 0), bus.ppu.vram[0x0811]);
}

test "HDMA H-Blank écran éteint : le premier bloc part tout de suite" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBusCgb(&buf);
    bus.write(0xFF40, 0x11); // écran éteint
    setupHdma(&bus, 0x20);
    bus.write(0xFF55, 0x81);
    try std.testing.expectEqual(@as(u8, 0x0F), bus.ppu.vram[0x080F]);
    try std.testing.expectEqual(@as(u8, 0), bus.ppu.vram[0x0811]);
    try std.testing.expectEqual(@as(u8, 0x00), bus.read(0xFF55));
}

test "mode DMG : registres HDMA absents" {
    var buf: [32 * 1024]u8 = undefined;
    var bus = try testBus(&buf);
    setupHdma(&bus, 0x10);
    bus.write(0xFF55, 0x00);
    try std.testing.expectEqual(@as(u8, 0xFF), bus.read(0xFF55));
    try std.testing.expectEqual(@as(u8, 0), bus.ppu.vram[0x080F]);
    try std.testing.expectEqual(@as(u16, 0), bus.dma_stall);
}
