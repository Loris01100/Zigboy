//! Sortie du son : format et gestion de la file audio. Sans dépendance à
//! SDL : testé par `zig build test`.
//!
//! Le cœur produit `sample_rate` échantillons stéréo par seconde *émulée*,
//! la carte son en consomme autant par seconde *réelle*. Les images étant
//! cadencées sur l'horloge réelle (pacing.zig), les deux débits sont
//! égaux, à la dérive des horloges près. Après chaque image, on pousse
//! ses échantillons dans la file de SDL, qui les joue à son rythme.
//!
//! Il suffit donc de garder une petite réserve dans la file, pour absorber
//! les irrégularités du réveil entre deux images :
//!
//! - file vide (démarrage, fenêtre déplacée, machine trop lente) : on
//!   remet une réserve de silence avant les échantillons, sinon chaque
//!   image jouée aussitôt reçue ferait des trous, donc des craquements ;
//! - file trop pleine (dérive accumulée) : on jette l'image, sinon la
//!   latence entre l'image et le son grandirait sans fin.
//!
//! En accélération (Tab), rien n'est poussé : le son serait joué en
//! retard, et la file se vide puis repart avec sa réserve au relâchement.

pub const sample_rate = 48_000;
pub const channels = 2;
/// Octets par trame audio : un échantillon `f32` par canal.
pub const bytes_per_frame = channels * @sizeOf(f32);

/// Volume appliqué par SDL : le mixage du cœur va jusqu'à ±1 environ.
pub const gain = 0.5;

/// Réserve de silence remise quand la file est vide : 50 ms, un peu
/// moins de 3 images.
pub const reserve_frames = sample_rate / 20;
/// Au-delà de 200 ms en file, les échantillons d'une image sont jetés.
pub const max_queued_frames = sample_rate / 5;

/// Silence de la durée de la réserve, prêt à être poussé.
pub const silence: [reserve_frames * channels]f32 = @splat(0);

pub const Action = enum {
    /// Pousser `silence` puis les échantillons de l'image.
    reserve_then_push,
    push,
    drop,
};

/// Que faire des échantillons d'une image, selon le nombre de trames
/// encore en file.
pub fn plan(queued_frames: usize) Action {
    if (queued_frames == 0) return .reserve_then_push;
    if (queued_frames >= max_queued_frames) return .drop;
    return .push;
}

const std = @import("std");
const gb = @import("gb");

test "plan : file vide -> réserve, file pleine -> rien, sinon on pousse" {
    try std.testing.expectEqual(Action.reserve_then_push, plan(0));
    try std.testing.expectEqual(Action.push, plan(1));
    try std.testing.expectEqual(Action.push, plan(reserve_frames));
    try std.testing.expectEqual(Action.push, plan(max_queued_frames - 1));
    try std.testing.expectEqual(Action.drop, plan(max_queued_frames));
}

test "une image d'échantillons tient dans le tampon du cœur" {
    // 70 224 dots par image, 4 194 304 par seconde.
    const per_frame = sample_rate * gb.ppu.dots_per_frame / 4_194_304 + 1;
    try std.testing.expect(per_frame <= gb.apu.sample_capacity);
    // Et la réserve couvre plus de deux images.
    try std.testing.expect(reserve_frames > 2 * per_frame);
}
