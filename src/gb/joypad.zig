//! Joypad : registre P1/JOYP (0xFF00).
//!
//! Les 8 touches sont câblées en matrice 2 × 4. Le jeu choisit une ou deux
//! rangées en mettant à 0 les bits 4-5, puis lit les colonnes dans les
//! bits 3-0. Tout est en logique inversée : 0 = sélectionné / appuyé.
//!
//!     bit       3       2       1       0
//!     bit 4=0   Bas     Haut    Gauche  Droite   (croix)
//!     bit 5=0   Start   Select  B       A        (boutons)
//!
//! Les bits 7-6 n'existent pas et se lisent à 1.
//!
//! Ce module ne connaît que l'état logique des touches : c'est au frontend
//! de traduire le clavier ou la manette en appels à `setButton`.

const std = @import("std");
const state = @import("state.zig");

/// Une touche de la Game Boy.
pub const Button = enum { right, left, up, down, a, b, select, start };

/// L'état des 8 touches, en logique « naturelle » (true = appuyé).
/// L'ordre des champs suit les bits matériels : quartet bas = croix,
/// quartet haut = boutons, ce qui permet d'extraire chaque groupe d'un
/// simple décalage.
pub const Buttons = packed struct(u8) {
    right: bool = false,
    left: bool = false,
    up: bool = false,
    down: bool = false,
    a: bool = false,
    b: bool = false,
    select: bool = false,
    start: bool = false,
};

pub const Joypad = struct {
    /// Touches actuellement appuyées.
    pressed: Buttons = .{},
    /// Bits 5-4 de P1 tels qu'écrits par le jeu (0 = groupe sélectionné).
    /// Au démarrage, la boot ROM laisse les deux groupes sélectionnés.
    selection: u2 = 0b00,

    /// Seule la sélection est sauvegardée : les touches appuyées sont
    /// celles du clavier au moment du chargement, pas celles d'alors.
    pub fn serialize(self: *const Joypad, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try state.writeFields(w, self, &.{"pressed"});
    }

    pub fn deserialize(self: *Joypad, r: *std.Io.Reader) state.ReadError!void {
        try state.readFields(r, self, &.{"pressed"});
    }

    /// Appuie sur une touche ou la relâche. Renvoie true si une ligne
    /// P10-P13 vient de passer de 1 à 0 (front descendant) : le bus doit
    /// alors demander l'interruption joypad. Une touche d'un groupe non
    /// sélectionné ne touche à aucune ligne, donc ne déclenche rien.
    pub fn setButton(self: *Joypad, button: Button, down: bool) bool {
        const before = self.lines();
        const mask = @as(u8, 1) << @backingInt(button);
        var bits: u8 = @bitCast(self.pressed);
        if (down) bits |= mask else bits &= ~mask;
        self.pressed = @bitCast(bits);
        return fallingEdge(before, self.lines());
    }

    fn fallingEdge(before: u4, after: u4) bool {
        return before & ~after != 0;
    }

    pub fn read(self: *const Joypad) u8 {
        return 0xC0 | @as(u8, self.selection) << 4 | self.lines();
    }

    /// Les lignes P10-P13 (bits 3-0 de P1), 0 = tirée à la masse.
    fn lines(self: *const Joypad) u4 {
        const bits: u8 = @bitCast(self.pressed);
        // Groupes en logique inversée : 0 = appuyé.
        const dpad: u4 = ~@as(u4, @truncate(bits));
        const actions: u4 = ~@as(u4, @truncate(bits >> 4));

        // Une colonne est tirée à 0 si une touche appuyée d'une rangée
        // sélectionnée la relie à la masse : d'où le ET quand les deux
        // rangées sont sélectionnées. Aucune rangée : tout reste à 1.
        var low: u4 = 0xF;
        if (self.selection & 0b01 == 0) low &= dpad;
        if (self.selection & 0b10 == 0) low &= actions;

        return low;
    }

    /// Seuls les bits 5-4 sont inscriptibles, le reste est ignoré.
    /// Sélectionner un groupe où une touche est déjà tenue tire aussi
    /// une ligne à 0 : renvoie true dans ce cas, comme `setButton`.
    pub fn write(self: *Joypad, value: u8) bool {
        const before = self.lines();
        self.selection = @truncate(value >> 4);
        return fallingEdge(before, self.lines());
    }
};

const testing = std.testing;

test "rien d'appuyé : 0xCF, 0xEF, 0xDF ou 0xFF selon la sélection" {
    var joypad: Joypad = .{};
    try testing.expectEqual(@as(u8, 0xCF), joypad.read()); // état au démarrage
    _ = joypad.write(0x00);
    try testing.expectEqual(@as(u8, 0xCF), joypad.read()); // les deux groupes
    _ = joypad.write(0x20);
    try testing.expectEqual(@as(u8, 0xEF), joypad.read()); // croix
    _ = joypad.write(0x10);
    try testing.expectEqual(@as(u8, 0xDF), joypad.read()); // boutons
    _ = joypad.write(0x30);
    try testing.expectEqual(@as(u8, 0xFF), joypad.read()); // aucun
}

test "une touche appuyée met son bit à 0 dans son groupe uniquement" {
    var joypad: Joypad = .{};
    _ = joypad.setButton(.up, true);
    _ = joypad.setButton(.start, true);

    _ = joypad.write(0x20); // croix : Haut = bit 2
    try testing.expectEqual(@as(u8, 0xEB), joypad.read());
    _ = joypad.write(0x10); // boutons : Start = bit 3
    try testing.expectEqual(@as(u8, 0xD7), joypad.read());
    _ = joypad.write(0x00); // les deux : ET des deux groupes
    try testing.expectEqual(@as(u8, 0xC3), joypad.read());
    _ = joypad.write(0x30); // aucun groupe : les touches sont invisibles
    try testing.expectEqual(@as(u8, 0xFF), joypad.read());

    _ = joypad.setButton(.up, false);
    _ = joypad.write(0x20);
    try testing.expectEqual(@as(u8, 0xEF), joypad.read());
}

test "chaque touche correspond au bon bit" {
    const cases = [_]struct { Button, u8, u4 }{
        .{ .right, 0x20, 0b1110 },  .{ .left, 0x20, 0b1101 },
        .{ .up, 0x20, 0b1011 },     .{ .down, 0x20, 0b0111 },
        .{ .a, 0x10, 0b1110 },      .{ .b, 0x10, 0b1101 },
        .{ .select, 0x10, 0b1011 }, .{ .start, 0x10, 0b0111 },
    };
    for (cases) |case| {
        var joypad: Joypad = .{};
        _ = joypad.setButton(case[0], true);
        _ = joypad.write(case[1]);
        try testing.expectEqual(@as(u4, case[2]), @as(u4, @truncate(joypad.read())));
    }
}

test "les bits 7-6 se lisent à 1 et l'écriture ne garde que les bits 5-4" {
    var joypad: Joypad = .{};
    _ = joypad.setButton(.a, true);
    _ = joypad.write(0xEF); // bits 7-6 et 3-0 ignorés, sélection = 0b10
    try testing.expectEqual(@as(u2, 0b10), joypad.selection);
    try testing.expectEqual(@as(u8, 0xC0), joypad.read() & 0xC0);
    try testing.expectEqual(@as(u8, 0xEF), joypad.read()); // A invisible : croix seule
}

test "front descendant : seulement pour une touche du groupe sélectionné" {
    var joypad: Joypad = .{};
    _ = joypad.write(0x20); // croix seule
    try testing.expect(joypad.setButton(.down, true)); // ligne P13 : 1 -> 0
    try testing.expect(!joypad.setButton(.down, true)); // déjà à 0 : pas de front
    try testing.expect(!joypad.setButton(.left, false)); // relâcher : rien
    try testing.expect(!joypad.setButton(.down, false)); // 0 -> 1 : front montant
    try testing.expect(!joypad.setButton(.a, true)); // boutons non sélectionnés

    // A est tenu : sélectionner son groupe tire P10 à 0.
    try testing.expect(joypad.write(0x10));
    try testing.expect(!joypad.write(0x10));
    try testing.expect(!joypad.write(0x30)); // désélection : front montant
}
