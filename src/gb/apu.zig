//! APU (Audio Processing Unit) : les quatre canaux du son, mixés en
//! échantillons stéréo pour le frontend.
//!
//!   canal 1  onde carrée, avec balayage de fréquence   NR10..NR14
//!   canal 2  onde carrée                                NR21..NR24
//!   canal 3  onde libre de 32 échantillons de 4 bits    NR30..NR34, 0xFF30..0xFF3F
//!   canal 4  bruit (registre à décalage, LFSR)          NR41..NR44
//!   mixage   volume (NR50), gauche/droite (NR51), alimentation (NR52)
//!
//! Chaque canal sort une valeur numérique de 0 à 15. Son DAC la convertit
//! en analogique (-1..1) ; DAC éteint, le canal se tait. Le DAC d'un
//! carré ou du bruit est allumé tant que les 5 bits hauts de NRx2 (volume
//! initial et sens de l'enveloppe) ne sont pas tous à 0 ; celui de l'onde
//! suit le bit 7 de NR30. Éteindre un DAC éteint aussi son canal.
//!
//! Un canal s'allume quand le jeu écrit le bit 7 de NRx4 (« trigger »),
//! si son DAC est allumé. Il s'éteint quand son compteur de longueur
//! arrive à 0 (si NRx4 bit 6 l'active), ou, pour le canal 1, quand le
//! balayage dépasse la fréquence 2047.
//!
//! Séquenceur de trames : à chaque front descendant du bit 4 de DIV
//! (512 Hz), il avance d'un pas sur 8 et cadence les modulateurs :
//!
//!   pas      0  1  2  3  4  5  6  7
//!   longueur x     x     x     x       256 Hz
//!   balayage       x           x       128 Hz
//!   enveloppe                     x     64 Hz
//!
//! Le bus détecte ces fronts (le timer possède DIV) et appelle
//! `clockFrameSequencer`.
//!
//! Sortie : avec `setSampleRate`, chaque `tick` accumule la sortie des
//! canaux à chaque M-cycle et, au rythme demandé, en fait la moyenne (un
//! filtre anti-repliement grossier mais gratuit), la mixe et la passe
//! dans un filtre passe-haut qui imite le condensateur de sortie : il
//! retire la composante continue des DAC. Le frontend lit les
//! échantillons avec `samples` puis les rend avec `clearSamples`.
//!
//! Écarts connus avec le vrai matériel (tests dmg_sound 09, 10 et 12) :
//! la RAM d'onde reste accessible quand le canal 3 joue (comme sur CGB),
//! et re-déclencher le canal 3 pendant une lecture ne corrompt pas sa RAM.

const std = @import("std");
const state = @import("state.zig");

/// M-cycles par seconde : l'horloge de 4 194 304 Hz divisée par 4.
pub const m_cycles_per_second = 1_048_576;

/// Échantillons stéréo gardés entre deux `clearSamples` : ~42 ms à
/// 48 kHz, plus de deux images. Au-delà, les échantillons sont perdus.
pub const sample_capacity = 2048;

// Index des registres dans `Apu.regs` : adresse − 0xFF10.
const nr10 = 0x00;
const nr11 = 0x01;
const nr12 = 0x02;
const nr13 = 0x03;
const nr14 = 0x04;
const nr21 = 0x06;
const nr22 = 0x07;
const nr23 = 0x08;
const nr24 = 0x09;
const nr30 = 0x0A;
const nr31 = 0x0B;
const nr32 = 0x0C;
const nr33 = 0x0D;
const nr34 = 0x0E;
const nr41 = 0x10;
const nr42 = 0x11;
const nr43 = 0x12;
const nr44 = 0x13;
const nr50 = 0x14;
const nr51 = 0x15;

/// Bits qui se lisent toujours à 1, de 0xFF10 à 0xFF2F : registres en
/// écriture seule (fréquences, longueurs), bits inexistants, adresses
/// inutilisées.
const read_masks = [0x20]u8{
    0x80, 0x3F, 0x00, 0xFF, 0xBF, // NR10..NR14
    0xFF, 0x3F, 0x00, 0xFF, 0xBF, // (0xFF15), NR21..NR24
    0x7F, 0xFF, 0x9F, 0xFF, 0xBF, // NR30..NR34
    0xFF, 0xFF, 0x00, 0x00, 0xBF, // (0xFF1F), NR41..NR44
    0x00, 0x00, 0x70, // NR50, NR51, NR52
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, // 0xFF27..0xFF2F
};

/// Registres après la ROM de boot d'une DMG (qui fait « ding » avec le
/// canal 1), tels qu'on les relit. Les bits masqués n'ont pas d'effet.
const post_boot_regs = [0x16]u8{
    0x80, 0xBF, 0xF3, 0xFF, 0xBF,
    0xFF, 0x3F, 0x00, 0xFF, 0xBF,
    0x7F, 0xFF, 0x9F, 0xFF, 0xBF,
    0xFF, 0xFF, 0x00, 0x00, 0xBF,
    0x77, 0xF3,
};

/// Formes d'onde des carrés (NRx1 bits 6-7), lues du bit 7 au bit 0 :
/// 12,5 %, 25 %, 50 % et 75 % du temps à 1.
const duty_patterns = [4]u8{ 0b0000_0001, 0b1000_0001, 0b1000_0111, 0b0111_1110 };

/// Compteur de longueur : éteint le canal quand il arrive à 0.
const Length = struct {
    counter: u16 = 0,
    /// NRx4 bit 6.
    enabled: bool = false,

    /// Pas du séquenceur. Renvoie `true` si le canal doit s'éteindre.
    fn clock(self: *Length) bool {
        if (!self.enabled or self.counter == 0) return false;
        self.counter -= 1;
        return self.counter == 0;
    }

    /// Écriture dans NRx4 : bit 6 (`enable`) et bit 7 (`trigger`).
    /// Renvoie `true` si le canal doit s'éteindre.
    ///
    /// Bizarrerie du matériel : si le prochain pas du séquenceur ne
    /// cadence pas la longueur (`extra_clock`), activer la longueur la
    /// décrémente aussitôt une fois ; de même pour la longueur maximale
    /// rechargée par un trigger.
    fn write(self: *Length, enable: bool, trigger: bool, max: u16, extra_clock: bool) bool {
        var off = false;
        if (!self.enabled and enable and extra_clock and self.counter > 0) {
            self.counter -= 1;
            off = self.counter == 0 and !trigger;
        }
        self.enabled = enable;
        if (trigger and self.counter == 0) {
            self.counter = max;
            if (enable and extra_clock) self.counter -= 1;
        }
        return off;
    }
};

/// Enveloppe de volume (NRx2) : bits 4-7 volume initial, bit 3 sens
/// (1 = monte), bits 0-2 période en pas de 64 Hz (0 = figée).
const Envelope = struct {
    volume: u4 = 0,
    timer: u3 = 0,

    fn trigger(self: *Envelope, nrx2: u8) void {
        self.volume = @intCast(nrx2 >> 4);
        self.timer = @truncate(nrx2);
    }

    fn clock(self: *Envelope, nrx2: u8) void {
        const period: u3 = @truncate(nrx2);
        if (period == 0) return;
        if (self.timer > 0) self.timer -= 1;
        if (self.timer != 0) return;
        self.timer = period;
        if (nrx2 & 0x08 != 0) {
            if (self.volume < 15) self.volume += 1;
        } else if (self.volume > 0) {
            self.volume -= 1;
        }
    }
};

fn envelopeDac(nrx2: u8) bool {
    return nrx2 & 0xF8 != 0;
}

/// Fréquence sur 11 bits : NRx3 en bits bas, NRx4 bits 0-2 en bits hauts.
fn frequency(regs: *const [0x16]u8, nrx3: usize) u11 {
    return @as(u11, regs[nrx3]) | @as(u11, regs[nrx3 + 1] & 0x07) << 8;
}

const Square = struct {
    on: bool = false,
    duty_pos: u3 = 0,
    /// Cycles d'horloge avant le prochain pas de la forme d'onde.
    timer: i32 = 0,
    length: Length = .{},
    envelope: Envelope = .{},

    /// Un pas tous les (2048 − fréquence) × 4 cycles d'horloge : la
    /// forme d'onde de 8 pas joue donc à 131 072 / (2048 − f) Hz.
    fn period(freq: u11) i32 {
        return (2048 - @as(i32, freq)) * 4;
    }

    fn trigger(self: *Square, nrx2: u8, freq: u11) void {
        self.on = envelopeDac(nrx2);
        self.timer = period(freq);
        self.envelope.trigger(nrx2);
    }

    fn run(self: *Square, freq: u11, t_cycles: i32) void {
        self.timer -= t_cycles;
        while (self.timer <= 0) {
            self.timer += period(freq);
            self.duty_pos +%= 1;
        }
    }

    fn output(self: *const Square, nrx1: u8) u4 {
        if (!self.on) return 0;
        const pattern = duty_patterns[nrx1 >> 6];
        const high = (pattern >> (7 - self.duty_pos)) & 1 != 0;
        return if (high) self.envelope.volume else 0;
    }
};

const Wave = struct {
    on: bool = false,
    /// Échantillon en cours (0..31) ; deux par octet, poids fort d'abord.
    position: u5 = 0,
    /// Dernier échantillon lu, celui qui sort.
    sample: u4 = 0,
    timer: i32 = 0,
    length: Length = .{},
    ram: [16]u8 = @splat(0),

    /// Un échantillon tous les (2048 − fréquence) × 2 cycles d'horloge.
    fn period(freq: u11) i32 {
        return (2048 - @as(i32, freq)) * 2;
    }

    fn trigger(self: *Wave, nr30_value: u8, freq: u11) void {
        self.on = nr30_value & 0x80 != 0;
        self.position = 0;
        // La DMG attend 6 cycles de plus avant le premier échantillon ;
        // l'échantillon déjà en mémoire tampon sort en attendant.
        self.timer = period(freq) + 6;
    }

    fn run(self: *Wave, freq: u11, t_cycles: i32) void {
        self.timer -= t_cycles;
        while (self.timer <= 0) {
            self.timer += period(freq);
            self.position +%= 1;
            const byte = self.ram[self.position >> 1];
            self.sample = @truncate(if (self.position & 1 == 0) byte >> 4 else byte);
        }
    }

    /// NR32 bits 5-6 : muet, 100 %, 50 %, 25 %.
    fn output(self: *const Wave, nr32_value: u8) u4 {
        if (!self.on) return 0;
        return switch (@as(u2, @truncate(nr32_value >> 5))) {
            0 => 0,
            1 => self.sample,
            2 => self.sample >> 1,
            3 => self.sample >> 2,
        };
    }
};

const Noise = struct {
    on: bool = false,
    /// Registre à décalage de 15 bits ; le bit 0 inversé sort.
    lfsr: u15 = 0x7FFF,
    timer: i32 = 0,
    length: Length = .{},
    envelope: Envelope = .{},

    /// NR43 : bits 0-2 diviseur (0 = 8, sinon 16 × r), bits 4-7 décalage.
    fn period(nr43_value: u8) i32 {
        const code: i32 = nr43_value & 0x07;
        const divisor: i32 = if (code == 0) 8 else code * 16;
        return divisor << @intCast(nr43_value >> 4);
    }

    fn trigger(self: *Noise, nrx2: u8, nr43_value: u8) void {
        self.on = envelopeDac(nrx2);
        self.lfsr = 0x7FFF;
        self.timer = period(nr43_value);
        self.envelope.trigger(nrx2);
    }

    fn run(self: *Noise, nr43_value: u8, t_cycles: i32) void {
        self.timer -= t_cycles;
        while (self.timer <= 0) {
            self.timer += period(nr43_value);
            self.shift(nr43_value);
        }
    }

    /// Le XOR des deux bits bas entre en bit 14 (et aussi en bit 6 en
    /// mode 7 bits, NR43 bit 3 : la séquence, plus courte, sonne plus
    /// « métallique »).
    fn shift(self: *Noise, nr43_value: u8) void {
        const bit: u15 = (self.lfsr ^ (self.lfsr >> 1)) & 1;
        self.lfsr = (self.lfsr >> 1) | (bit << 14);
        if (nr43_value & 0x08 != 0) self.lfsr = (self.lfsr & ~@as(u15, 1 << 6)) | (bit << 6);
    }

    fn output(self: *const Noise) u4 {
        if (!self.on or self.lfsr & 1 != 0) return 0;
        return self.envelope.volume;
    }
};

pub const Apu = struct {
    /// Valeurs écrites dans 0xFF10..0xFF25 ; on relit `regs | read_masks`.
    /// Les canaux y lisent fréquences, formes d'onde et enveloppes.
    regs: [0x16]u8 = post_boot_regs,
    /// NR52 bit 7. Éteint, l'APU se tait et ignore les écritures.
    powered: bool = true,
    /// Game Boy Color : l'extinction remet aussi les compteurs de longueur
    /// à zéro, et NRx1 ne s'écrit plus tant que l'APU est éteint. Découle
    /// du modèle : non sauvegardé.
    cgb: bool = false,
    /// Prochain pas du séquenceur de trames (0..7).
    frame_step: u3 = 0,
    // Après la ROM de boot, le canal 1 est encore allumé, volume à 0.
    square1: Square = .{ .on = true },
    square2: Square = .{},
    wave: Wave = .{},
    noise: Noise = .{},

    // Balayage du canal 1 (NR10 : bits 4-6 période, bit 3 sens
    // (1 = descend), bits 0-2 décalage).
    sweep_timer: u4 = 0,
    sweep_enabled: bool = false,
    /// Copie de la fréquence sur laquelle travaille le balayage.
    sweep_shadow: u11 = 0,
    /// Un calcul en mode descendant a eu lieu depuis le dernier trigger.
    sweep_negate_used: bool = false,

    // Sortie. `sample_rate` à 0 : aucun échantillon (tests, headless).
    sample_rate: u32 = 0,
    /// Avance de `sample_rate` par M-cycle ; un échantillon à chaque
    /// passage de `m_cycles_per_second`.
    phase: u32 = 0,
    /// Somme des sorties numériques de chaque canal depuis le dernier
    /// échantillon, et nombre de M-cycles sommés.
    sums: [4]u32 = @splat(0),
    sum_count: u32 = 0,
    hpf_factor: f32 = 0,
    hpf_left: f32 = 0,
    hpf_right: f32 = 0,
    /// Échantillons stéréo entrelacés (gauche, droite), entre -1 et 1
    /// environ.
    sample_buf: [sample_capacity * 2]f32 = undefined,
    sample_len: usize = 0,
    /// Échantillons perdus faute de place dans `sample_buf`.
    dropped_samples: u64 = 0,

    /// Champs non sauvegardés : `cgb`, qui découle du modèle, et ceux de
    /// la sortie audio, propres au frontend (fréquence, filtre, tampon),
    /// pas à l'état de la machine.
    const unsaved: []const []const u8 = &.{
        "cgb",
        "sample_rate",
        "phase",
        "sums",
        "sum_count",
        "hpf_factor",
        "hpf_left",
        "hpf_right",
        "sample_buf",
        "sample_len",
        "dropped_samples",
    };

    pub fn serialize(self: *const Apu, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try state.writeFields(w, self, unsaved);
    }

    pub fn deserialize(self: *Apu, r: *std.Io.Reader) state.ReadError!void {
        try state.readFields(r, self, unsaved);
    }

    pub fn read(self: *const Apu, addr: u16) u8 {
        return switch (addr) {
            0xFF10...0xFF25 => self.regs[addr - 0xFF10] | read_masks[addr - 0xFF10],
            0xFF26 => {
                var value: u8 = 0x70;
                if (self.powered) value |= 0x80;
                if (self.square1.on) value |= 0x01;
                if (self.square2.on) value |= 0x02;
                if (self.wave.on) value |= 0x04;
                if (self.noise.on) value |= 0x08;
                return value;
            },
            0xFF27...0xFF2F => 0xFF,
            0xFF30...0xFF3F => self.wave.ram[self.waveRamIndex(addr)],
            else => unreachable,
        };
    }

    pub fn write(self: *Apu, addr: u16, value: u8) void {
        switch (addr) {
            0xFF10...0xFF25 => if (self.powered)
                self.writeRegister(addr - 0xFF10, value)
            else if (!self.cgb)
                self.writeLengthPoweredOff(addr - 0xFF10, value),
            0xFF26 => self.setPower(value & 0x80 != 0),
            0xFF27...0xFF2F => {},
            0xFF30...0xFF3F => self.wave.ram[self.waveRamIndex(addr)] = value,
            else => unreachable,
        }
    }

    /// Canal 3 allumé, le CPU tombe sur l'octet en cours de lecture
    /// (comportement CGB ; la DMG est plus capricieuse).
    fn waveRamIndex(self: *const Apu, addr: u16) usize {
        if (self.wave.on) return self.wave.position >> 1;
        return addr - 0xFF30;
    }

    fn writeRegister(self: *Apu, i: usize, value: u8) void {
        // 0xFF15 et 0xFF1F n'existent pas.
        if (i == 0x05 or i == 0x0F) return;
        self.regs[i] = value;
        switch (i) {
            nr10 => if (self.sweep_negate_used and value & 0x08 == 0) {
                // Repasser en montée après un calcul descendant éteint
                // le canal.
                self.square1.on = false;
            },
            nr11 => self.square1.length.counter = 64 - @as(u16, value & 0x3F),
            nr12 => if (!envelopeDac(value)) {
                self.square1.on = false;
            },
            nr14 => self.writeNr14(value),
            nr21 => self.square2.length.counter = 64 - @as(u16, value & 0x3F),
            nr22 => if (!envelopeDac(value)) {
                self.square2.on = false;
            },
            nr24 => {
                const trigger = value & 0x80 != 0;
                if (self.square2.length.write(value & 0x40 != 0, trigger, 64, self.extraLengthClock()))
                    self.square2.on = false;
                if (trigger) self.square2.trigger(self.regs[nr22], frequency(&self.regs, nr23));
            },
            nr30 => if (value & 0x80 == 0) {
                self.wave.on = false;
            },
            nr31 => self.wave.length.counter = 256 - @as(u16, value),
            nr34 => {
                const trigger = value & 0x80 != 0;
                if (self.wave.length.write(value & 0x40 != 0, trigger, 256, self.extraLengthClock()))
                    self.wave.on = false;
                if (trigger) self.wave.trigger(self.regs[nr30], frequency(&self.regs, nr33));
            },
            nr41 => self.noise.length.counter = 64 - @as(u16, value & 0x3F),
            nr42 => if (!envelopeDac(value)) {
                self.noise.on = false;
            },
            nr44 => {
                const trigger = value & 0x80 != 0;
                if (self.noise.length.write(value & 0x40 != 0, trigger, 64, self.extraLengthClock()))
                    self.noise.on = false;
                if (trigger) self.noise.trigger(self.regs[nr42], self.regs[nr43]);
            },
            else => {},
        }
    }

    /// Sur DMG, les compteurs de longueur restent accessibles quand
    /// l'APU est éteint (sans la forme d'onde des carrés). Pas sur GBC.
    fn writeLengthPoweredOff(self: *Apu, i: usize, value: u8) void {
        switch (i) {
            nr11 => self.square1.length.counter = 64 - @as(u16, value & 0x3F),
            nr21 => self.square2.length.counter = 64 - @as(u16, value & 0x3F),
            nr31 => self.wave.length.counter = 256 - @as(u16, value),
            nr41 => self.noise.length.counter = 64 - @as(u16, value & 0x3F),
            else => {},
        }
    }

    fn writeNr14(self: *Apu, value: u8) void {
        const trigger = value & 0x80 != 0;
        if (self.square1.length.write(value & 0x40 != 0, trigger, 64, self.extraLengthClock()))
            self.square1.on = false;
        if (!trigger) return;
        const freq = frequency(&self.regs, nr13);
        self.square1.trigger(self.regs[nr12], freq);
        const sweep_period: u3 = @truncate(self.regs[nr10] >> 4);
        const shift: u3 = @truncate(self.regs[nr10]);
        self.sweep_shadow = freq;
        self.sweep_timer = sweepReload(sweep_period);
        self.sweep_enabled = sweep_period != 0 or shift != 0;
        self.sweep_negate_used = false;
        // Avec un décalage, un premier calcul vérifie tout de suite le
        // débordement (sans changer la fréquence).
        if (shift != 0) _ = self.sweepCalc();
    }

    /// Le prochain pas du séquenceur ne cadence pas la longueur.
    fn extraLengthClock(self: *const Apu) bool {
        return self.frame_step & 1 == 1;
    }

    fn sweepReload(period: u3) u4 {
        return if (period == 0) 8 else period;
    }

    /// Nouvelle fréquence du balayage ; au-delà de 2047, le canal 1
    /// s'éteint.
    fn sweepCalc(self: *Apu) u12 {
        const shift: u3 = @truncate(self.regs[nr10]);
        const delta = self.sweep_shadow >> shift;
        if (self.regs[nr10] & 0x08 != 0) {
            self.sweep_negate_used = true;
            return self.sweep_shadow - delta;
        }
        const new = @as(u12, self.sweep_shadow) + delta;
        if (new > 2047) self.square1.on = false;
        return new;
    }

    fn clockSweep(self: *Apu) void {
        if (self.sweep_timer > 0) self.sweep_timer -= 1;
        if (self.sweep_timer != 0) return;
        const sweep_period: u3 = @truncate(self.regs[nr10] >> 4);
        self.sweep_timer = sweepReload(sweep_period);
        if (!self.sweep_enabled or sweep_period == 0) return;
        const new = self.sweepCalc();
        const shift: u3 = @truncate(self.regs[nr10]);
        if (new <= 2047 and shift != 0) {
            self.sweep_shadow = @intCast(new);
            self.regs[nr13] = @truncate(new);
            self.regs[nr14] = (self.regs[nr14] & 0xF8) | @as(u8, @intCast(new >> 8));
            // Second calcul, seulement pour le débordement.
            _ = self.sweepCalc();
        }
    }

    fn setPower(self: *Apu, on: bool) void {
        if (on == self.powered) return;
        self.powered = on;
        if (on) {
            self.frame_step = 0;
            return;
        }
        // Extinction : tous les registres à 0 et les canaux éteints. La
        // RAM d'onde et (sur DMG) les compteurs de longueur survivent.
        @memset(&self.regs, 0);
        const lengths: [4]u16 = if (self.cgb) @splat(0) else .{
            self.square1.length.counter,
            self.square2.length.counter,
            self.wave.length.counter,
            self.noise.length.counter,
        };
        const wave_ram = self.wave.ram;
        self.square1 = .{ .length = .{ .counter = lengths[0] } };
        self.square2 = .{ .length = .{ .counter = lengths[1] } };
        self.wave = .{ .length = .{ .counter = lengths[2] }, .ram = wave_ram };
        self.noise = .{ .length = .{ .counter = lengths[3] } };
        self.sweep_timer = 0;
        self.sweep_enabled = false;
        self.sweep_shadow = 0;
        self.sweep_negate_used = false;
    }

    /// Un pas du séquenceur de trames (512 Hz). Appelé par le bus à
    /// chaque front descendant du bit 4 de DIV.
    pub fn clockFrameSequencer(self: *Apu) void {
        if (!self.powered) return;
        switch (self.frame_step) {
            0, 4 => self.clockLengths(),
            2, 6 => {
                self.clockLengths();
                self.clockSweep();
            },
            7 => {
                self.square1.envelope.clock(self.regs[nr12]);
                self.square2.envelope.clock(self.regs[nr22]);
                self.noise.envelope.clock(self.regs[nr42]);
            },
            else => {},
        }
        self.frame_step +%= 1;
    }

    fn clockLengths(self: *Apu) void {
        if (self.square1.length.clock()) self.square1.on = false;
        if (self.square2.length.clock()) self.square2.on = false;
        if (self.wave.length.clock()) self.wave.on = false;
        if (self.noise.length.clock()) self.noise.on = false;
    }

    /// Fait avancer les canaux de `m_cycles` M-cycles et produit les
    /// échantillons qui tombent dans cet intervalle.
    pub fn tick(self: *Apu, m_cycles: u8) void {
        for (0..m_cycles) |_| {
            if (self.powered) {
                if (self.square1.on) self.square1.run(frequency(&self.regs, nr13), 4);
                if (self.square2.on) self.square2.run(frequency(&self.regs, nr23), 4);
                if (self.wave.on) self.wave.run(frequency(&self.regs, nr33), 4);
                if (self.noise.on) self.noise.run(self.regs[nr43], 4);
            }
            if (self.sample_rate != 0) self.accumulate();
        }
    }

    /// Choisit la fréquence d'échantillonnage de la sortie (0 = pas de
    /// sortie). Au plus un échantillon par M-cycle.
    pub fn setSampleRate(self: *Apu, rate: u32) void {
        std.debug.assert(rate <= m_cycles_per_second);
        self.sample_rate = rate;
        self.phase = 0;
        self.sums = @splat(0);
        self.sum_count = 0;
        // Charge du condensateur conservée d'un cycle d'horloge au
        // suivant : 0,999958 (valeur mesurée sur DMG, citée par les Pan
        // Docs), ramenée à la durée d'un échantillon.
        if (rate != 0) self.hpf_factor = std.math.pow(f32, 0.999958, 4_194_304.0 / @as(f32, @floatFromInt(rate)));
    }

    /// Les échantillons produits depuis le dernier `clearSamples`.
    pub fn samples(self: *const Apu) []const f32 {
        return self.sample_buf[0..self.sample_len];
    }

    pub fn clearSamples(self: *Apu) void {
        self.sample_len = 0;
    }

    fn accumulate(self: *Apu) void {
        self.sums[0] += self.square1.output(self.regs[nr11]);
        self.sums[1] += self.square2.output(self.regs[nr21]);
        self.sums[2] += self.wave.output(self.regs[nr32]);
        self.sums[3] += self.noise.output();
        self.sum_count += 1;
        self.phase += self.sample_rate;
        if (self.phase >= m_cycles_per_second) {
            self.phase -= m_cycles_per_second;
            self.emitSample();
        }
    }

    fn emitSample(self: *Apu) void {
        const dacs = [4]bool{
            envelopeDac(self.regs[nr12]),
            envelopeDac(self.regs[nr22]),
            self.regs[nr30] & 0x80 != 0,
            envelopeDac(self.regs[nr42]),
        };
        const count: f32 = @floatFromInt(self.sum_count);
        const panning = self.regs[nr51];
        var left: f32 = 0;
        var right: f32 = 0;
        inline for (0..4) |ch| {
            if (dacs[ch]) {
                // Moyenne sur l'intervalle, de 0..15 vers -1..1.
                const analog = @as(f32, @floatFromInt(self.sums[ch])) / count / 7.5 - 1.0;
                if (panning & (0x10 << ch) != 0) left += analog;
                if (panning & (0x01 << ch) != 0) right += analog;
            }
        }
        self.sums = @splat(0);
        self.sum_count = 0;

        // NR50 : volume 0..7 de chaque côté, soit 1/8 à 8/8. Divisé par
        // 4 canaux : l'ensemble reste entre -1 et 1.
        const volume = self.regs[nr50];
        left *= @as(f32, @floatFromInt((volume >> 4 & 0x07) + 1)) / 32.0;
        right *= @as(f32, @floatFromInt((volume & 0x07) + 1)) / 32.0;

        const out_left = left - self.hpf_left;
        self.hpf_left = left - out_left * self.hpf_factor;
        const out_right = right - self.hpf_right;
        self.hpf_right = right - out_right * self.hpf_factor;

        if (self.sample_len + 2 > self.sample_buf.len) {
            self.dropped_samples += 1;
            return;
        }
        self.sample_buf[self.sample_len] = out_left;
        self.sample_buf[self.sample_len + 1] = out_right;
        self.sample_len += 2;
    }
};

// --- Tests -----------------------------------------------------------------

const testing = std.testing;

/// APU éteint puis rallumé : registres à 0, séquenceur au pas 0.
fn freshApu() Apu {
    var apu: Apu = .{};
    apu.write(0xFF26, 0x00);
    apu.write(0xFF26, 0x80);
    return apu;
}

test "état après la ROM de boot : NR52 = 0xF1, NR50 = 0x77, NR51 = 0xF3" {
    const apu: Apu = .{};
    try testing.expectEqual(@as(u8, 0xF1), apu.read(0xFF26));
    try testing.expectEqual(@as(u8, 0x77), apu.read(0xFF24));
    try testing.expectEqual(@as(u8, 0xF3), apu.read(0xFF25));
    try testing.expectEqual(@as(u8, 0xBF), apu.read(0xFF11));
}

test "lecture : bits en écriture seule et inexistants lus à 1" {
    var apu = freshApu();
    for (0xFF10..0xFF30) |a| {
        const addr: u16 = @intCast(a);
        if (addr == 0xFF26) continue;
        apu.write(addr, 0x00);
        try testing.expectEqual(read_masks[addr - 0xFF10], apu.read(addr));
    }
    try testing.expectEqual(@as(u8, 0xF0), apu.read(0xFF26));
}

test "extinction : registres effacés et écritures ignorées, sauf la RAM d'onde" {
    var apu = freshApu();
    apu.write(0xFF24, 0x55);
    apu.write(0xFF30, 0x12);
    apu.write(0xFF26, 0x00);
    try testing.expectEqual(@as(u8, 0x00), apu.read(0xFF24));
    try testing.expectEqual(@as(u8, 0x70), apu.read(0xFF26));
    apu.write(0xFF24, 0x77);
    try testing.expectEqual(@as(u8, 0x00), apu.read(0xFF24));
    // La RAM d'onde survit et reste accessible.
    try testing.expectEqual(@as(u8, 0x12), apu.read(0xFF30));
    apu.write(0xFF3F, 0x34);
    try testing.expectEqual(@as(u8, 0x34), apu.read(0xFF3F));
}

test "extinction : la longueur survit sur DMG, pas sur GBC" {
    for ([_]bool{ false, true }) |cgb| {
        var apu = freshApu();
        apu.cgb = cgb;
        apu.write(0xFF20, 0x30); // NR41 : longueur 64 - 0x30 = 16
        apu.write(0xFF26, 0x00);
        // Éteint, NR41 ne s'écrit que sur DMG.
        apu.write(0xFF20, 0x3F);
        try testing.expectEqual(@as(u16, if (cgb) 0 else 1), apu.noise.length.counter);
    }
}

test "trigger : le canal s'allume, sa longueur l'éteint" {
    var apu = freshApu();
    apu.write(0xFF12, 0xF0); // DAC allumé
    apu.write(0xFF11, 0x3F); // longueur 64 - 63 = 1
    apu.write(0xFF14, 0xC0); // trigger + longueur active
    try testing.expectEqual(@as(u8, 0x01), apu.read(0xFF26) & 0x0F);
    apu.clockFrameSequencer(); // pas 0 : cadence la longueur
    try testing.expectEqual(@as(u8, 0x00), apu.read(0xFF26) & 0x0F);
}

test "trigger avec DAC éteint : le canal reste éteint" {
    var apu = freshApu();
    apu.write(0xFF17, 0x00);
    apu.write(0xFF19, 0x80);
    try testing.expectEqual(@as(u8, 0x00), apu.read(0xFF26) & 0x0F);
    // Et éteindre le DAC éteint un canal qui joue.
    apu.write(0xFF17, 0x08);
    apu.write(0xFF19, 0x80);
    try testing.expectEqual(@as(u8, 0x02), apu.read(0xFF26) & 0x0F);
    apu.write(0xFF17, 0x00);
    try testing.expectEqual(@as(u8, 0x00), apu.read(0xFF26) & 0x0F);
}

test "longueur : activée avant un pas qui ne la cadence pas, elle décompte une fois de plus" {
    var apu = freshApu();
    apu.clockFrameSequencer(); // prochain pas : 1, sans longueur
    apu.write(0xFF21, 0x08);
    apu.write(0xFF20, 0x3E); // longueur 2
    apu.write(0xFF23, 0x80); // trigger, longueur inactive
    try testing.expectEqual(@as(u8, 0x08), apu.read(0xFF26) & 0x0F);
    apu.write(0xFF23, 0x40); // activation : 2 -> 1
    try testing.expectEqual(@as(u8, 0x08), apu.read(0xFF26) & 0x0F);
    apu.clockFrameSequencer(); // pas 1 : rien
    apu.clockFrameSequencer(); // pas 2 : 1 -> 0
    try testing.expectEqual(@as(u8, 0x00), apu.read(0xFF26) & 0x0F);
}

test "balayage : un débordement dès le trigger éteint le canal 1" {
    var apu = freshApu();
    apu.write(0xFF10, 0x11); // période 1, montée, décalage 1
    apu.write(0xFF12, 0xF0);
    apu.write(0xFF13, 0xFF);
    apu.write(0xFF14, 0x87); // fréquence 2047 : 2047 + 1023 > 2047
    try testing.expectEqual(@as(u8, 0x00), apu.read(0xFF26) & 0x01);
}

test "balayage : la fréquence monte de f >> décalage à chaque période" {
    var apu = freshApu();
    apu.write(0xFF10, 0x12); // période 1, montée, décalage 2
    apu.write(0xFF12, 0xF0);
    apu.write(0xFF13, 0x00);
    apu.write(0xFF14, 0x84); // fréquence 0x400
    try testing.expectEqual(@as(u8, 0x01), apu.read(0xFF26) & 0x01);
    for (0..3) |_| apu.clockFrameSequencer(); // pas 0, 1, 2 : balayage au pas 2
    try testing.expectEqual(@as(u11, 0x500), frequency(&apu.regs, nr13));
}

test "carré : un pas de forme d'onde tous les (2048 - f) × 4 cycles" {
    var apu = freshApu();
    apu.write(0xFF16, 0x80); // 50 % : 1 sur les pas 0, 5, 6, 7
    apu.write(0xFF17, 0xF0);
    apu.write(0xFF18, 0x00);
    apu.write(0xFF19, 0x87); // fréquence 1792 : 1024 cycles, 256 M-cycles
    try testing.expectEqual(@as(u3, 0), apu.square2.duty_pos);
    try testing.expectEqual(@as(u4, 15), apu.square2.output(apu.regs[nr21]));
    apu.tick(255);
    try testing.expectEqual(@as(u3, 0), apu.square2.duty_pos);
    apu.tick(1);
    try testing.expectEqual(@as(u3, 1), apu.square2.duty_pos);
    try testing.expectEqual(@as(u4, 0), apu.square2.output(apu.regs[nr21]));
    for (0..4) |_| apu.tick(255);
    apu.tick(4); // 5 pas en tout
    try testing.expectEqual(@as(u3, 5), apu.square2.duty_pos);
    try testing.expectEqual(@as(u4, 15), apu.square2.output(apu.regs[nr21]));
}

test "enveloppe : le volume descend d'un cran toutes les n × 1/64 s" {
    var apu = freshApu();
    apu.write(0xFF21, 0xA2); // volume 10, descente, période 2
    apu.write(0xFF23, 0x80);
    try testing.expectEqual(@as(u4, 10), apu.noise.envelope.volume);
    for (0..8) |_| apu.clockFrameSequencer(); // un pas 7
    try testing.expectEqual(@as(u4, 10), apu.noise.envelope.volume);
    for (0..8) |_| apu.clockFrameSequencer(); // deuxième pas 7
    try testing.expectEqual(@as(u4, 9), apu.noise.envelope.volume);
}

test "bruit : le LFSR, en 15 puis en 7 bits" {
    var noise: Noise = .{};
    noise.shift(0x00);
    try testing.expectEqual(@as(u15, 0x3FFF), noise.lfsr);
    noise.lfsr = 0x7FFF;
    noise.shift(0x08);
    try testing.expectEqual(@as(u15, 0x3FBF), noise.lfsr);
    noise.lfsr = 0x0001; // bits 0 et 1 différents : un 1 entre en bit 14
    noise.shift(0x00);
    try testing.expectEqual(@as(u15, 0x4000), noise.lfsr);
}

test "onde : échantillons lus dans la RAM, poids fort d'abord" {
    var apu = freshApu();
    apu.write(0xFF30, 0xAB);
    apu.write(0xFF31, 0xCD);
    apu.write(0xFF1A, 0x80);
    apu.write(0xFF1C, 0x20); // 100 %
    apu.write(0xFF1D, 0xFF);
    apu.write(0xFF1E, 0x87); // fréquence 2047 : 2 cycles par échantillon
    apu.tick(2); // 8 cycles − 6 de délai : position 1
    try testing.expectEqual(@as(u5, 1), apu.wave.position);
    try testing.expectEqual(@as(u4, 0xB), apu.wave.output(apu.regs[nr32]));
    apu.tick(1);
    try testing.expectEqual(@as(u5, 3), apu.wave.position);
    try testing.expectEqual(@as(u4, 0xD), apu.wave.output(apu.regs[nr32]));
    apu.write(0xFF1C, 0x60); // 25 %
    try testing.expectEqual(@as(u4, 0x3), apu.wave.output(apu.regs[nr32]));
}

test "sortie : 48 000 échantillons stéréo par seconde émulée" {
    var apu = freshApu();
    apu.setSampleRate(48_000);
    var frames: usize = 0;
    var cycles: u32 = 0;
    while (cycles < m_cycles_per_second) : (cycles += 4) {
        apu.tick(4);
        if (apu.sample_len > 1000) {
            frames += apu.samples().len / 2;
            apu.clearSamples();
        }
    }
    frames += apu.samples().len / 2;
    try testing.expectEqual(@as(usize, 48_000), frames);
    try testing.expectEqual(@as(u64, 0), apu.dropped_samples);
}

test "sortie : silence quand l'APU est éteint, son quand un carré joue" {
    var apu = freshApu();
    apu.setSampleRate(48_000);
    apu.write(0xFF26, 0x00);
    apu.tick(255);
    for (apu.samples()) |s| try testing.expectEqual(@as(f32, 0), s);
    apu.clearSamples();

    apu.write(0xFF26, 0x80);
    apu.write(0xFF24, 0x77);
    apu.write(0xFF25, 0x22); // canal 2 à gauche et à droite
    apu.write(0xFF16, 0x80);
    apu.write(0xFF17, 0xF0);
    apu.write(0xFF18, 0x00);
    apu.write(0xFF19, 0x86); // 512 Hz
    for (0..40) |_| apu.tick(255);
    var max: f32 = 0;
    for (apu.samples()) |s| max = @max(max, @abs(s));
    try testing.expect(max > 0.1);
    try testing.expect(max < 1.0);
}

test "sortie : tampon plein, les échantillons en trop sont comptés" {
    var apu = freshApu();
    apu.setSampleRate(m_cycles_per_second); // un par M-cycle
    for (0..sample_capacity + 10) |_| apu.tick(1);
    try testing.expectEqual(@as(usize, sample_capacity * 2), apu.samples().len);
    try testing.expectEqual(@as(u64, 10), apu.dropped_samples);
}
