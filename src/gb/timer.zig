//! Timer : DIV, TIMA, TMA, TAC (0xFF04..0xFF07).
//!
//! Tout part d'un compteur interne 16 bits qui avance de 4 à chaque
//! M-cycle (donc de 1 par cycle d'horloge). DIV en est l'octet haut.
//!
//! TIMA n'a pas de compteur à lui : il s'incrémente sur le front
//! descendant du signal
//!
//!     (bit du compteur choisi par TAC) AND (TAC bit 2, timer actif)
//!
//! c'est-à-dire quand ce signal passe de 1 à 0. Le bit surveillé :
//!
//!     TAC & 3 :  00     01      10     11
//!     bit     :  9      3       5      7
//!     TIMA    :  4096   262144  65536  16384 Hz
//!
//! Avec ce modèle, les cas limites se règlent d'eux-mêmes : remettre DIV
//! à 0 alors que le bit surveillé vaut 1, ou couper le timer via TAC
//! pendant que ce bit vaut 1, fait tomber le signal et donne un tick.
//!
//! Le débordement de TIMA ne recharge pas TMA tout de suite :
//!
//!     M-cycle A (celui du débordement) : TIMA vaut 00. Une écriture dans
//!                TIMA pendant ce cycle annule le rechargement et
//!                l'interruption.
//!     M-cycle B (le suivant) : TIMA reçoit TMA et l'interruption est
//!                demandée. Une écriture dans TIMA pendant ce cycle est
//!                ignorée ; une écriture dans TMA passe aussi dans TIMA.

const std = @import("std");
const state = @import("state.zig");

pub const Timer = struct {
    /// Compteur interne. DIV = octet haut.
    counter: u16 = 0,
    /// TIMA (0xFF05) : le compteur visible, incrémenté au rythme de TAC.
    tima: u8 = 0,
    /// TMA (0xFF06) : valeur rechargée dans TIMA à chaque débordement.
    tma: u8 = 0,
    /// TAC (0xFF07) : bit 2 = actif, bits 1-0 = fréquence. 3 bits utiles.
    tac: u3 = 0,
    /// TIMA vient de déborder (cycle A) : le rechargement depuis TMA et
    /// l'interruption auront lieu au M-cycle suivant.
    reload_pending: bool = false,
    /// TIMA vient d'être rechargé depuis TMA (cycle B) : jusqu'au
    /// prochain M-cycle, écrire TIMA est sans effet et écrire TMA recharge
    /// TIMA aussi.
    reloading: bool = false,

    /// Sans `reload_pending` ni `reloading`, ajoutés en version 7 et
    /// écrits à la fin du fichier (voir `GameBoy.saveState`).
    pub fn serialize(self: *const Timer, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try state.writeFields(w, self, unsaved);
    }

    pub fn deserialize(self: *Timer, r: *std.Io.Reader) state.ReadError!void {
        try state.readFields(r, self, unsaved);
    }

    const unsaved: []const []const u8 = &.{ "reload_pending", "reloading" };

    /// Fait avancer le timer de `m_cycles` M-cycles.
    /// Renvoie `true` si TIMA a été rechargé depuis TMA : il faut demander
    /// l'interruption Timer.
    pub fn tick(self: *Timer, m_cycles: u8) bool {
        var reloaded = false;
        for (0..m_cycles) |_| {
            self.reloading = false;
            if (self.reload_pending) {
                self.reload_pending = false;
                self.reloading = true;
                self.tima = self.tma;
                reloaded = true;
            }
            const before = self.signal();
            self.counter +%= 4;
            if (before and !self.signal()) self.incrementTima();
        }
        return reloaded;
    }

    pub fn read(self: *const Timer, addr: u16) u8 {
        return switch (addr) {
            0xFF04 => @truncate(self.counter >> 8),
            0xFF05 => self.tima,
            0xFF06 => self.tma,
            // Les bits 3 à 7 de TAC n'existent pas et se lisent à 1.
            0xFF07 => @as(u8, self.tac) | 0xF8,
            else => unreachable,
        };
    }

    /// Écrit un registre. Une écriture dans DIV ou TAC peut faire tomber
    /// le signal, donc avancer (et déborder) TIMA.
    pub fn write(self: *Timer, addr: u16, value: u8) void {
        const before = self.signal();
        switch (addr) {
            // Quelle que soit la valeur écrite, tout le compteur repart de 0.
            0xFF04 => self.counter = 0,
            0xFF05 => if (!self.reloading) {
                self.tima = value;
                self.reload_pending = false;
            },
            0xFF06 => {
                self.tma = value;
                if (self.reloading) self.tima = value;
            },
            0xFF07 => self.tac = @truncate(value),
            else => unreachable,
        }
        if (before and !self.signal()) self.incrementTima();
    }

    /// Le signal dont le front descendant fait avancer TIMA.
    fn signal(self: *const Timer) bool {
        if (self.tac & 0b100 == 0) return false;
        const bit: u4 = switch (@as(u2, @truncate(self.tac))) {
            0b00 => 9,
            0b01 => 3,
            0b10 => 5,
            0b11 => 7,
        };
        return (self.counter >> bit) & 1 != 0;
    }

    /// En cas de débordement, TIMA passe à 00 et le rechargement attend
    /// le M-cycle suivant.
    fn incrementTima(self: *Timer) void {
        const result = @addWithOverflow(self.tima, 1);
        self.tima = result[0];
        if (result[1] == 1) self.reload_pending = true;
    }
};

// --- Tests -----------------------------------------------------------------

const expectEqual = std.testing.expectEqual;

test "DIV vaut 1 après 64 M-cycles, 4 après 256" {
    var t: Timer = .{};
    _ = t.tick(63);
    try expectEqual(@as(u8, 0), t.read(0xFF04));
    _ = t.tick(1);
    try expectEqual(@as(u8, 1), t.read(0xFF04));
    _ = t.tick(192);
    try expectEqual(@as(u8, 4), t.read(0xFF04));
}

test "DIV : toute écriture remet le compteur entier à 0" {
    var t: Timer = .{};
    _ = t.tick(100);
    t.write(0xFF04, 0xAB);
    try expectEqual(@as(u16, 0), t.counter);
    try expectEqual(@as(u8, 0), t.read(0xFF04));
}

test "TIMA ne bouge pas quand TAC bit 2 vaut 0" {
    var t: Timer = .{};
    t.write(0xFF07, 0b001);
    _ = t.tick(255);
    _ = t.tick(255);
    try expectEqual(@as(u8, 0), t.tima);
}

test "TIMA : TAC=01 (bit 3) -> +1 tous les 4 M-cycles" {
    var t: Timer = .{};
    t.write(0xFF07, 0b101);
    _ = t.tick(3);
    try expectEqual(@as(u8, 0), t.tima);
    _ = t.tick(1);
    try expectEqual(@as(u8, 1), t.tima);
    _ = t.tick(40);
    try expectEqual(@as(u8, 11), t.tima);
}

test "TIMA : TAC=00 (bit 9) -> +1 tous les 256 M-cycles" {
    var t: Timer = .{};
    t.write(0xFF07, 0b100);
    _ = t.tick(255);
    try expectEqual(@as(u8, 0), t.tima);
    _ = t.tick(1);
    try expectEqual(@as(u8, 1), t.tima);
}

test "débordement de TIMA : rechargé avec TMA, interruption demandée" {
    var t: Timer = .{};
    t.write(0xFF06, 0x42);
    t.write(0xFF05, 0xFF);
    t.write(0xFF07, 0b101);
    try expectEqual(false, t.tick(4));
    try expectEqual(true, t.tick(1)); // un M-cycle plus tard
    try expectEqual(@as(u8, 0x42), t.tima);
    try expectEqual(false, t.tick(3));
    try expectEqual(@as(u8, 0x43), t.tima);
}

test "débordement : TIMA vaut 00 un M-cycle, puis reçoit TMA" {
    var t: Timer = .{};
    t.write(0xFF06, 0x42);
    t.write(0xFF05, 0xFF);
    t.write(0xFF07, 0b101);
    try expectEqual(false, t.tick(4)); // débordement au 4e M-cycle
    try expectEqual(@as(u8, 0x00), t.tima);
    try expectEqual(true, t.tick(1));
    try expectEqual(@as(u8, 0x42), t.tima);
}

test "écrire TIMA pendant le M-cycle à 00 annule le rechargement" {
    var t: Timer = .{};
    t.write(0xFF06, 0x42);
    t.write(0xFF05, 0xFF);
    t.write(0xFF07, 0b101);
    _ = t.tick(4);
    t.write(0xFF05, 0x10);
    try expectEqual(false, t.tick(1));
    try expectEqual(@as(u8, 0x10), t.tima);
}

test "M-cycle du rechargement : écrire TIMA est ignoré, écrire TMA passe dans TIMA" {
    var t: Timer = .{};
    t.write(0xFF06, 0x42);
    t.write(0xFF05, 0xFF);
    t.write(0xFF07, 0b101);
    _ = t.tick(5);
    t.write(0xFF05, 0x10);
    try expectEqual(@as(u8, 0x42), t.tima);
    t.write(0xFF06, 0x77);
    try expectEqual(@as(u8, 0x77), t.tima);
    // Au M-cycle suivant, tout redevient normal.
    _ = t.tick(1);
    t.write(0xFF06, 0x55);
    try expectEqual(@as(u8, 0x77), t.tima);
}

test "reset de DIV quand le bit surveillé vaut 1 : TIMA prend un tick" {
    var t: Timer = .{};
    t.write(0xFF07, 0b101); // bit 3
    _ = t.tick(2); // compteur = 8 : bit 3 à 1
    try expectEqual(@as(u8, 0), t.tima);
    t.write(0xFF04, 0);
    try expectEqual(@as(u8, 1), t.tima);

    // Bit surveillé à 0 : le reset ne donne rien.
    _ = t.tick(1); // compteur = 4 : bit 3 à 0
    t.write(0xFF04, 0);
    try expectEqual(@as(u8, 1), t.tima);

    // Et le tick provoqué par un reset peut faire déborder.
    t.tima = 0xFF;
    _ = t.tick(2);
    t.write(0xFF04, 0);
    try expectEqual(@as(u8, 0), t.tima);
    try expectEqual(true, t.tick(1)); // rechargé (TMA = 0) un M-cycle plus tard
}

test "couper le timer via TAC quand le bit surveillé vaut 1 : un tick" {
    var t: Timer = .{};
    t.write(0xFF07, 0b101);
    _ = t.tick(2); // bit 3 à 1
    t.write(0xFF07, 0b001);
    try expectEqual(@as(u8, 1), t.tima);
}

test "TAC : les bits 3-7 se lisent à 1" {
    var t: Timer = .{};
    try expectEqual(@as(u8, 0xF8), t.read(0xFF07));
    t.write(0xFF07, 0xFF);
    try expectEqual(@as(u8, 0xFF), t.read(0xFF07));
}
