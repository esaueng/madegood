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
    // Sharing is off for now (#202): nobody else can open a session, so say what zones will do.
    return "Zones are cut out of any session you share once sharing is available. You always see your whole track. Click or tap the map to add a zone.";
  }
  return `Mark places you want kept private, such as home or your usual launch spots. ${how}`;
}
