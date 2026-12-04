/**
 * The Privacy zones introduction in Settings. `sharing` is the server's setting
 * (GET /api/config): undefined until it loads, so no claim about who can see sessions is made
 * until the answer is known.
 */
export function privacyZonesIntro(sharing: boolean | undefined): string {
  const how = "Click or tap the map, or use your location, to place a zone.";
  if (sharing === true) {
    return `Hide the parts of your tracks near home or your usual launch spots. Anyone else who opens a shared or public session sees the track with these areas cut out. You always see your whole track. ${how}`;
  }
  if (sharing === false) {
    return `Mark places you want kept private, such as home or your usual launch spots. Your sessions are private: only you can see them, and you always see the whole track. Zones are saved with your account and included in your data export. ${how}`;
  }
  return `Mark places you want kept private, such as home or your usual launch spots. ${how}`;
}
