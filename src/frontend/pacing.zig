//! Cadence des images : 59,73 Hz, la fréquence réelle du Game Boy. Sans
//! dépendance à SDL : testé par `zig build test`.
//!
//! On garde une *échéance* (la date, en ns, où l'image suivante doit
//! commencer) et on l'avance d'une durée d'image à chaque fois, au lieu
//! d'attendre une durée fixe après chaque image : le temps passé à émuler
//! et à afficher ne s'ajoute pas, et les petits retards de réveil ne
//! s'accumulent pas.

const gb = @import("gb");

/// Fréquence de l'horloge du Game Boy (DMG), en Hz.
pub const clock_hz = 4_194_304;

/// Durée d'une image : 70 224 dots à 4 194 304 Hz, soit ~16,742 706 ms
/// (59,73 Hz). Arrondie à la ns : l'erreur (0,3 ns par image) est
/// négligeable.
pub const frame_ns: u64 = gb.ppu.dots_per_frame * 1_000_000_000 / clock_hz;

/// L'échéance de l'image suivante, à partir de celle de l'image en cours
/// (`deadline`) et de l'heure actuelle (`now`). L'appelant attend jusqu'à
/// la valeur renvoyée si elle est dans le futur.
///
/// Un petit retard (moins d'une image) est rattrapé : l'image suivante
/// part tout de suite et l'échéance reste sur la grille. Au-delà (fenêtre
/// déplacée, machine surchargée, point d'arrêt), on recale l'échéance sur
/// maintenant au lieu d'enchaîner des images en rafale pour rattraper.
pub fn nextDeadline(deadline: u64, now: u64) u64 {
    const next = deadline + frame_ns;
    if (now >= next + frame_ns) return now;
    return next;
}

/// En accélération (Tab maintenu), on n'attend plus entre les images et
/// on n'en affiche qu'une sur `turbo_present_every` : l'envoi à la carte
/// graphique coûterait plus cher que l'émulation elle-même.
pub const turbo_present_every = 8;

const std = @import("std");

test "frame_ns : 59,73 images par seconde" {
    try std.testing.expectEqual(@as(u64, 16_742_706), frame_ns);
    const fps = 1e9 / @as(f64, @floatFromInt(frame_ns));
    try std.testing.expectApproxEqAbs(59.7275, fps, 0.0001);
}

test "nextDeadline : en avance, l'échéance avance d'une image" {
    try std.testing.expectEqual(1000 + frame_ns, nextDeadline(1000, 1000 + 5_000_000));
}

test "nextDeadline : l'échéance s'accumule, sans dériver" {
    // Chaque réveil arrive 1 ms trop tard : l'échéance reste pourtant
    // sur la grille, 600 images = exactement 600 durées d'image.
    var deadline: u64 = 0;
    for (0..600) |_| {
        const now = deadline + frame_ns + 1_000_000;
        deadline = nextDeadline(deadline, now);
    }
    try std.testing.expectEqual(600 * frame_ns, deadline);
}

test "nextDeadline : un retard de moins d'une image est rattrapé" {
    const now = frame_ns + frame_ns / 2;
    try std.testing.expectEqual(frame_ns, nextDeadline(0, now));
}

test "nextDeadline : un gros retard recale l'échéance sur maintenant" {
    const now = 10 * frame_ns + 123;
    try std.testing.expectEqual(now, nextDeadline(0, now));
}
