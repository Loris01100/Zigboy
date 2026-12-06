//! Modèle de console émulé : Game Boy (DMG) ou Game Boy Color (CGB).
//!
//! Le modèle est fixé au démarrage et ne change plus. Il se choisit
//! d'après l'octet 0x0143 de l'en-tête (voir `Header.cgb_flag`) :
//!   bit 7 à 0  jeu Game Boy seulement      → DMG
//!   0x80       compatible avec les deux    → CGB
//!   0xC0       Game Boy Color seulement    → CGB
//! Les autres valeurs avec le bit 7 (0x84, 0x88...) sont des variantes de
//! 0x80 : elles servaient à la ROM de boot de la GBC, qui les traite comme
//! « compatible ».

const std = @import("std");

pub const Model = enum {
    dmg,
    cgb,

    /// Le modèle qu'une vraie GBC adopterait pour ce jeu.
    pub fn detect(cgb_flag: u8) Model {
        return if (cgb_flag & 0x80 != 0) .cgb else .dmg;
    }
};

test "detect : d'après l'octet 0x0143" {
    try std.testing.expectEqual(Model.dmg, Model.detect(0x00));
    try std.testing.expectEqual(Model.cgb, Model.detect(0x80));
    try std.testing.expectEqual(Model.cgb, Model.detect(0xC0));
    // Une lettre du titre (ASCII, bit 7 à 0) dans un vieux jeu.
    try std.testing.expectEqual(Model.dmg, Model.detect('E'));
}
